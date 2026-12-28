// Package cliproxy 从 CLIProxyAPI 管理接口读取 Claude / Codex OAuth 用量。
package cliproxy

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/lureiny/quota-pulse/core/config"
	"github.com/lureiny/quota-pulse/core/model"
	"github.com/lureiny/quota-pulse/core/provider"
)

const (
	providerType = "cliproxy"
	apiPrefix    = "/v0/management"
)

func init() {
	provider.Register(providerType, New)
}

type accountInfo struct {
	kind             string
	chatGPTAccountID string
	disabled         bool
}

type usageSnapshot struct {
	meters    []model.Meter
	tier      string
	fetchedAt time.Time
	status    model.Status
}

func (s usageSnapshot) pulse(acc model.Account) model.AccountPulse {
	return model.AccountPulse{
		AccountID: acc.ID,
		Name:      acc.Name,
		Platform:  acc.Platform,
		Provider:  providerType,
		Tier:      s.tier,
		Status:    cmp.Or(s.status, model.StatusOK),
		Meters:    s.meters,
		UpdatedAt: s.fetchedAt,
		State:     acc.State,
	}
}

// Provider 实现 provider.Provider。
type Provider struct {
	name       string
	client     *provider.Client
	accountIDs map[string]struct{}
	kindFilter string

	mu       sync.Mutex
	accounts map[string]accountInfo
	cache    map[string]usageSnapshot
}

// New 是注册到工厂表的构造函数。
func New(cfg config.ProviderConfig) (provider.Provider, error) {
	baseURL := strings.TrimSpace(cfg.BaseURL)
	if strings.TrimRight(baseURL, "/") == "" {
		return nil, fmt.Errorf("cliproxy: base_url required")
	}
	auth := provider.AuthScheme{Header: "Authorization", Prefix: "Bearer ", Token: cfg.APIKey}
	client, err := provider.NewClient(baseURL, auth, cfg.Proxy)
	if err != nil {
		return nil, fmt.Errorf("cliproxy: %w", err)
	}
	var ids map[string]struct{}
	if len(cfg.Accounts.IDs) != 0 {
		ids = make(map[string]struct{}, len(cfg.Accounts.IDs))
		for _, id := range cfg.Accounts.IDs {
			ids[id] = struct{}{}
		}
	}
	return &Provider{
		name:       cmp.Or(cfg.Name, providerType),
		client:     client,
		accountIDs: ids,
		kindFilter: normalizeKind(cfg.Accounts.Filter["provider"]),
		cache:      make(map[string]usageSnapshot),
	}, nil
}

func (p *Provider) Type() string        { return providerType }
func (p *Provider) DisplayName() string { return p.name }

// SetLabel 将流量采样归入对应实例。
func (p *Provider) SetLabel(label string) { p.client.Label = label }

func (p *Provider) Capabilities() provider.Capabilities {
	return provider.Capabilities{
		HasRollingWindows: true,
		DefaultMeterIDs:   []string{"five_hour", "seven_day"},
	}
}

func normalizeKind(kind string) string {
	return strings.ReplaceAll(strings.ToLower(strings.TrimSpace(kind)), "_", "-")
}

func (p *Provider) ListAccounts(ctx context.Context) ([]model.Account, error) {
	data, err := p.client.DoRaw(ctx, http.MethodGet, apiPrefix+"/auth-files", nil)
	if err != nil {
		return nil, err
	}
	var list authFileList
	if err := json.Unmarshal(data, &list); err != nil {
		return nil, fmt.Errorf("decode auth files: %w", err)
	}

	out := make([]model.Account, 0, len(list.Files))
	accounts := make(map[string]accountInfo, len(list.Files))
	for _, file := range list.Files {
		id := string(file.AuthIndex)
		if id == "" {
			continue
		}
		if len(p.accountIDs) != 0 {
			if _, ok := p.accountIDs[id]; !ok {
				continue
			}
		}
		kind := file.Type
		if file.Provider != nil {
			kind = *file.Provider
		}
		kind = normalizeKind(kind)
		if p.kindFilter != "" && p.kindFilter != kind {
			continue
		}
		var platform string
		info := accountInfo{kind: kind, disabled: file.Disabled}
		switch kind {
		case "claude":
			platform = "anthropic"
		case "codex":
			platform = "openai"
			info.chatGPTAccountID = file.codexAccountID()
		default:
			continue
		}
		accounts[id] = info
		out = append(out, model.Account{
			ID:       id,
			Name:     cmp.Or(file.Label, file.Email, file.Name),
			Platform: platform,
			Type:     "oauth",
			Status:   file.Status,
			Provider: providerType,
			State:    accountState(file),
		})
	}
	p.mu.Lock()
	p.accounts = accounts
	p.mu.Unlock()
	return out, nil
}

func (p *Provider) FetchUsage(ctx context.Context, acc model.Account, opt provider.FetchOptions) (model.AccountPulse, error) {
	p.mu.Lock()
	info := p.accounts[acc.ID]
	cached, hasCache := p.cache[acc.ID]
	p.mu.Unlock()

	// 停用账号不回源。被动轮询已有结果时只读缓存,保留原始拉取时间。
	if info.disabled || (acc.State != nil && acc.State.Code == model.StateInactive) || (!opt.Fresh && hasCache) {
		return cached.pulse(acc), nil
	}

	data, status, err := p.requestUsage(ctx, acc.ID, info)
	if err != nil {
		return p.fetchFailure(acc, err)
	}
	if status < 200 || status >= 300 {
		err := upstreamError(status, data)
		var pulseStatus model.Status
		switch status {
		case http.StatusUnauthorized:
			pulseStatus = model.StatusNeedsReauth
		case http.StatusForbidden:
			pulseStatus = model.StatusForbidden
		default:
			return p.fetchFailure(acc, err)
		}
		pulse := usageSnapshot{status: pulseStatus}.pulse(acc)
		pulse.Error = err.Error()
		return pulse, nil
	}

	usage, err := decodeUsage(info.kind, data, time.Now())
	if err != nil {
		return p.fetchFailure(acc, err)
	}
	p.mu.Lock()
	p.cache[acc.ID] = usage
	p.mu.Unlock()
	return usage.pulse(acc), nil
}

// 无成功缓存时产出错误卡片;已有缓存时交由 poller 保留上次快照。
func (p *Provider) fetchFailure(acc model.Account, err error) (model.AccountPulse, error) {
	p.mu.Lock()
	_, hasCache := p.cache[acc.ID]
	p.mu.Unlock()
	if hasCache {
		return model.AccountPulse{}, err
	}
	pulse := usageSnapshot{status: model.StatusError}.pulse(acc)
	pulse.Error = err.Error()
	return pulse, nil
}

func (p *Provider) requestUsage(ctx context.Context, id string, info accountInfo) ([]byte, int, error) {
	req := apiCallRequest{
		AuthIndex: id,
		Method:    http.MethodGet,
		Header: map[string]string{
			"Authorization": "Bearer $TOKEN$",
			"Content-Type":  "application/json",
		},
	}
	switch info.kind {
	case "claude":
		req.URL = "https://api.anthropic.com/api/oauth/usage"
		req.Header["Accept"] = "application/json"
		req.Header["anthropic-beta"] = "oauth-2025-04-20"
		req.Header["User-Agent"] = "claude-cli/2.1.280 (external, cli)"
	case "codex":
		req.URL = "https://chatgpt.com/backend-api/wham/usage"
		req.Header["User-Agent"] = "codex-tui/0.149.1 (Mac OS 26.5.2; arm64) iTerm.app/3.6.11 (codex-tui; 0.149.1)"
		if info.chatGPTAccountID != "" {
			req.Header["Chatgpt-Account-Id"] = info.chatGPTAccountID
		}
	default:
		return nil, 0, fmt.Errorf("account %q not listed", id)
	}
	body, err := json.Marshal(req)
	if err != nil {
		return nil, 0, err
	}
	data, err := p.client.DoRaw(ctx, http.MethodPost, apiPrefix+"/api-call", body)
	if err != nil {
		return nil, 0, err
	}
	var resp apiCallResponse
	if err := json.Unmarshal(data, &resp); err != nil {
		return nil, 0, fmt.Errorf("decode api-call: %w", err)
	}
	if resp.StatusCode == 0 {
		return nil, 0, fmt.Errorf("decode api-call: missing status_code")
	}
	data, err = resp.payload()
	return data, resp.StatusCode, err
}

func decodeUsage(kind string, data []byte, now time.Time) (usageSnapshot, error) {
	data = bytes.TrimSpace(data)
	if len(data) == 0 || data[0] != '{' {
		return usageSnapshot{}, fmt.Errorf("decode %s usage: expected JSON object", kind)
	}
	usage := usageSnapshot{fetchedAt: now}
	switch kind {
	case "claude":
		var u claudeUsage
		if err := json.Unmarshal(data, &u); err != nil {
			return usageSnapshot{}, fmt.Errorf("decode claude usage: %w", err)
		}
		usage.meters = u.meters(now)
	case "codex":
		var u codexUsage
		if err := json.Unmarshal(data, &u); err != nil {
			return usageSnapshot{}, fmt.Errorf("decode codex usage: %w", err)
		}
		usage.meters = u.meters(now)
		usage.tier = cmp.Or(u.PlanType, u.PlanTypeCamel)
	default:
		return usageSnapshot{}, fmt.Errorf("unsupported usage provider %q", kind)
	}
	usage.status = meterStatus(usage.meters)
	return usage, nil
}
