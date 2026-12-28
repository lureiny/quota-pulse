package cliproxy

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/lureiny/quota-pulse/core/config"
	"github.com/lureiny/quota-pulse/core/model"
	"github.com/lureiny/quota-pulse/core/provider"
)

func TestDecodeUsage(t *testing.T) {
	now := time.Date(2026, 7, 1, 12, 0, 0, 0, time.UTC)
	type wantMeter struct {
		id, label string
		util      float64
		resetIn   int64
	}
	tests := []struct {
		name, kind, payload, tier string
		status                    model.Status
		meters                    []wantMeter
	}{
		{
			name: "Claude scoped Fable and other windows",
			kind: "claude",
			payload: `{
				"five_hour":{"utilization":10,"resets_at":"2026-07-01T13:00:00Z"},
				"seven_day":null,"seven_day_opus":{"resets_at":"2026-07-06T00:00:00Z"},
				"seven_day_sonnet":{"utilization":80,"resets_at":null},
				"seven_day_oauth_apps":{"utilization":55},"iguana_necktie":{"utilization":90},
				"limits":[
					{"kind":"weekly_scoped","percent":70,"scope":{"model":{"display_name":"Fable"}}},
					{"kind":"weekly_scoped","percent":null,"is_active":true,"scope":{"model":{"display_name":"Fable"}}},
					{"kind":"daily","percent":100,"is_active":true,"scope":{"model":{"display_name":"Fable"}}},
					{"kind":"weekly_scoped","percent":100,"is_active":true,"scope":{"model":{"display_name":"Sonnet"}}},
					{"kind":"weekly_scoped","percent":25,"is_active":true,"scope":{"model":{"display_name":"FABLE 5"}},"resets_at":"2026-07-02T12:00:00Z"}
				]
			}`,
			status: model.StatusWarning,
			meters: []wantMeter{{"five_hour", "5h", 0.10, 3600}, {"seven_day_sonnet", "7d Sonnet", 0.80, 0}, {"seven_day_fable", "7d Fable", 0.25, 86400}},
		},
		{
			name: "Claude legacy Fable and exhausted Opus",
			kind: "claude",
			payload: `{
				"seven_day":{"utilization":0},
				"seven_day_opus":{"utilization":100,"resets_at":"2026-07-01T11:59:00Z"},
				"iguana_necktie":{"utilization":49}
			}`,
			status: model.StatusRateLimited,
			meters: []wantMeter{{"seven_day", "7d", 0, 0}, {"seven_day_opus", "7d Opus", 1, -60}, {"seven_day_fable", "7d Fable", 0.49, 0}},
		},
		{
			name:    "Claude dollar-denominated Fable is excluded",
			kind:    "claude",
			payload: `{"iguana_necktie":{"utilization":90,"remaining_dollars":0}}`,
			status:  model.StatusOK,
		},
		{
			name: "Claude inactive scoped Fable precedes legacy",
			kind: "claude",
			payload: `{
				"limits":[{"kind":"weekly_scoped","percent":0,"scope":{"model":{"display_name":"Fable"}}}],
				"iguana_necktie":{"utilization":90}
			}`,
			status: model.StatusOK,
			meters: []wantMeter{{"seven_day_fable", "7d Fable", 0, 0}},
		},
		{
			name: "Codex duration determines window identity",
			kind: "codex",
			payload: fmt.Sprintf(`{"plan_type":"plus","rate_limit":{
				"primary_window":{"used_percent":81,"limit_window_seconds":604800,"reset_at":%d,"reset_after_seconds":10},
				"secondary_window":{"used_percent":10,"limit_window_seconds":18000}
			}}`, now.Unix()+7200),
			tier:   "plus",
			status: model.StatusWarning,
			meters: []wantMeter{{"seven_day", "7d", 0.81, 7200}, {"five_hour", "5h", 0.10, 0}},
		},
		{
			name: "Codex camelCase, monthly, blocked and reset fallback",
			kind: "codex",
			payload: fmt.Sprintf(`{"planType":"pro","rateLimit":{"limitReached":true,
				"primaryWindow":{"limitWindowSeconds":2419200,"resetAfterSeconds":120},
				"secondaryWindow":{"usedPercent":20,"limitWindowSeconds":1,"resetAt":%d}
			}}`, now.Unix()+60),
			tier:   "pro",
			status: model.StatusRateLimited,
			meters: []wantMeter{{"monthly", "30d", 1, 120}, {"seven_day", "7d", 0.20, 60}},
		},
		{
			name:    "Codex disallowed and primary fallback",
			kind:    "codex",
			payload: `{"rate_limit":{"allowed":false,"primary_window":{}}}`,
			status:  model.StatusRateLimited,
			meters:  []wantMeter{{"five_hour", "5h", 1, 0}},
		},
		{
			name:    "Codex missing percentages are skipped when allowed",
			kind:    "codex",
			payload: `{"rate_limit":{"allowed":true,"primary_window":{},"secondary_window":null}}`,
			status:  model.StatusOK,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := decodeUsage(tt.kind, []byte(tt.payload), now)
			if err != nil {
				t.Fatal(err)
			}
			if got.tier != tt.tier || got.status != tt.status || !got.fetchedAt.Equal(now) || len(got.meters) != len(tt.meters) {
				t.Fatalf("usage = %+v, want tier %q, status %q, timestamp %v and %d meters", got, tt.tier, tt.status, now, len(tt.meters))
			}
			for i, want := range tt.meters {
				meter := got.meters[i]
				if meter.ID != want.id || meter.Label != want.label || meter.Kind != model.KindRollingWindow || meter.Unit != model.UnitPercent || meter.Utilization == nil || *meter.Utilization != want.util {
					t.Errorf("meter[%d] = %+v, want %s %q at %f", i, meter, want.id, want.label, want.util)
				}
				if want.resetIn == 0 {
					if meter.ResetsAt != nil || meter.RemainingSecs != nil {
						t.Errorf("%s should have no reset: %+v", want.id, meter)
					}
				} else if reset := now.Add(time.Duration(want.resetIn) * time.Second); meter.ResetsAt == nil || !meter.ResetsAt.Equal(reset) {
					t.Errorf("%s reset = %v, want %v", want.id, meter.ResetsAt, reset)
				}
				if want.resetIn > 0 && (meter.RemainingSecs == nil || *meter.RemainingSecs != want.resetIn) || want.resetIn < 0 && meter.RemainingSecs != nil {
					t.Errorf("%s countdown = %v for reset in %d seconds", want.id, meter.RemainingSecs, want.resetIn)
				}
			}
		})
	}
}

func TestAuthFileIDs(t *testing.T) {
	jwt := "header." + base64.RawURLEncoding.EncodeToString([]byte(`{"https://api.openai.com/auth":{"chatgpt_account_id":"jwt-id"}}`)) + ".signature"
	tests := []struct {
		name, payload, authIndex, accountID string
	}{
		{"string index", `{"auth_index":"0004"}`, "0004", ""},
		{"numeric index exact", `{"auth_index":9007199254740993}`, "9007199254740993", ""},
		{"direct ID precedes metadata", `{"chatgpt_account_id":"direct","metadata":{"chatgpt_account_id":"metadata"}}`, "", "direct"},
		{"metadata ID", `{"metadata":{"chatgpt_account_id":"metadata"}}`, "", "metadata"},
		{"attributes ID", `{"attributes":{"chatgpt_account_id":"attributes"}}`, "", "attributes"},
		{"JWT nested claims", fmt.Sprintf(`{"id_token":%q}`, jwt), "", "jwt-id"},
		{"decoded claims", `{"id_token":{"chatgpt_account_id":"claims-id"}}`, "", "claims-id"},
		{"decoded nested claims", `{"metadata":{"id_token":{"https://api.openai.com/auth":{"chatgpt_account_id":"nested-id"}}}}`, "", "nested-id"},
		{"malformed token ignored", `{"id_token":"invalid","attributes":{"id_token":{"chatgpt_account_id":"fallback"}}}`, "", "fallback"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var file authFile
			if err := json.Unmarshal([]byte(tt.payload), &file); err != nil {
				t.Fatal(err)
			}
			if got := string(file.AuthIndex); got != tt.authIndex {
				t.Errorf("auth_index = %q, want %q", got, tt.authIndex)
			}
			if got := file.codexAccountID(); got != tt.accountID {
				t.Errorf("ChatGPT account ID = %q, want %q", got, tt.accountID)
			}
		})
	}
}

func TestFetchUsageCache(t *testing.T) {
	var calls atomic.Int32
	var warmStatus atomic.Int32
	var disableWarm atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Authorization"); got != "Bearer management-test" {
			t.Errorf("management authorization = %q", got)
		}
		switch r.URL.Path {
		case apiPrefix + "/auth-files":
			if r.Method != http.MethodGet || r.Header.Get("If-None-Match") != "" {
				t.Errorf("auth-files method = %s, conditional headers = %v", r.Method, r.Header)
			}
			w.Header().Set("ETag", `"auth-list"`)
			fmt.Fprintf(w, `{"files":[
				{"auth_index":"warm","provider":"CLAUDE","label":"Claude Prod","email":"fallback@example.com","status":"ready","disabled":%t},
				{"auth_index":"cold","type":"claude","name":"cold.json","status":"error","status_message":"expired"},
				{"auth_index":123,"provider":"codex","email":"codex@example.com","status":"ready","unavailable":true,
					"status_message":"retry later","next_retry_after":"2026-07-02T12:00:00Z","attributes":{"chatgpt_account_id":"codex-id"}},
				{"auth_index":"other","provider":"gemini"}
			]}`, disableWarm.Load())
		case apiPrefix + "/api-call":
			calls.Add(1)
			if r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/json" {
				t.Errorf("api-call method = %s, Content-Type = %q", r.Method, r.Header.Get("Content-Type"))
			}
			var req apiCallRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode api-call request: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			if req.Method != http.MethodGet || req.Header["Authorization"] != "Bearer $TOKEN$" || req.Header["Content-Type"] != "application/json" {
				t.Errorf("invalid api-call request: %+v", req)
			}
			if req.AuthIndex == "123" {
				if req.URL != "https://chatgpt.com/backend-api/wham/usage" || req.Header["Chatgpt-Account-Id"] != "codex-id" || !strings.HasPrefix(req.Header["User-Agent"], "codex-tui/") {
					t.Errorf("invalid Codex api-call request: %+v", req)
				}
				fmt.Fprint(w, `{"status_code":200,"body":{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":81}}}}`)
				return
			}
			if req.URL != "https://api.anthropic.com/api/oauth/usage" || req.Header["Accept"] != "application/json" || req.Header["User-Agent"] != "claude-cli/2.1.280 (external, cli)" || req.Header["anthropic-beta"] != "oauth-2025-04-20" {
				t.Errorf("invalid Claude api-call request: %+v", req)
			}
			if req.AuthIndex != "warm" {
				fmt.Fprint(w, `{"status_code":500,"body":{"error":{"message":"upstream unavailable"}}}`)
				return
			}
			switch warmStatus.Load() {
			case http.StatusUnauthorized:
				fmt.Fprint(w, `{"status_code":401,"body":{"error":"expired token"}}`)
			case http.StatusForbidden:
				fmt.Fprint(w, `{"status_code":403,"body":{"message":"access denied"}}`)
			case http.StatusInternalServerError:
				fmt.Fprint(w, `{"status_code":500,"body":{"error":{"message":"upstream unavailable"}}}`)
			default:
				fmt.Fprint(w, `{"status_code":200,"body":"{\"five_hour\":{\"utilization\":25}}"}`)
			}
		default:
			t.Errorf("unexpected path: %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	ctx := t.Context()
	cfg := config.ProviderConfig{BaseURL: srv.URL + "/", APIKey: "management-test"}
	p, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	list := func(p provider.Provider) []model.Account {
		t.Helper()
		accounts, err := p.ListAccounts(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return accounts
	}
	accounts := list(p)
	if len(accounts) != 3 {
		t.Fatalf("accounts = %+v, want Claude and Codex only", accounts)
	}
	warm, cold, codex := accounts[0], accounts[1], accounts[2]
	if warm.Name != "Claude Prod" || warm.Platform != "anthropic" || warm.Status != "ready" || warm.Provider != "cliproxy" || warm.Type != "oauth" || warm.State.Code != model.StateOK {
		t.Errorf("warm account = %+v, state = %+v", warm, warm.State)
	}
	if cold.Name != "cold.json" || cold.State.Code != model.StateError || cold.State.Severity != model.SeverityDanger || cold.State.Reason != "expired" {
		t.Errorf("cold account = %+v, state = %+v", cold, cold.State)
	}
	retryAt := time.Date(2026, 7, 2, 12, 0, 0, 0, time.UTC)
	if codex.ID != "123" || codex.Name != "codex@example.com" || codex.Platform != "openai" || codex.State.Code != model.StateTempUnschedulable || codex.State.Severity != model.SeverityWarning || codex.State.Reason != "retry later" || codex.State.ResetsAt == nil || !codex.State.ResetsAt.Equal(retryAt) {
		t.Errorf("Codex account = %+v, state = %+v", codex, codex.State)
	}

	fresh := provider.FetchOptions{Fresh: true}
	passive := provider.FetchOptions{}
	first, err := p.FetchUsage(ctx, warm, fresh)
	if err != nil || first.AutoRefresh || first.Status != model.StatusOK || len(first.Meters) != 1 || first.Meters[0].ID != "five_hour" || first.Meters[0].Utilization == nil || *first.Meters[0].Utilization != 0.25 || first.UpdatedAt.IsZero() || calls.Load() != 1 {
		t.Fatalf("fresh = %+v, err = %v, api-call requests = %d", first, err, calls.Load())
	}
	cached, err := p.FetchUsage(ctx, warm, passive)
	if err != nil || cached.Status != first.Status || !cached.UpdatedAt.Equal(first.UpdatedAt) || len(cached.Meters) != 1 || calls.Load() != 1 {
		t.Fatalf("passive = %+v, err = %v, api-call requests = %d", cached, err, calls.Load())
	}
	warmStatus.Store(http.StatusInternalServerError)
	if _, err := p.FetchUsage(ctx, warm, fresh); err == nil || err.Error() != "upstream HTTP 500: upstream unavailable" || calls.Load() != 2 {
		t.Fatalf("warm failure err = %v, api-call requests = %d", err, calls.Load())
	}
	failed, err := p.FetchUsage(ctx, cold, passive)
	if err != nil || failed.Status != model.StatusError || failed.Error != "upstream HTTP 500: upstream unavailable" || failed.State != cold.State || failed.AutoRefresh || calls.Load() != 3 {
		t.Fatalf("cold failure = %+v, err = %v, api-call requests = %d", failed, err, calls.Load())
	}
	for _, tt := range []struct {
		code   int32
		status model.Status
		err    string
	}{
		{http.StatusUnauthorized, model.StatusNeedsReauth, "upstream HTTP 401: expired token"},
		{http.StatusForbidden, model.StatusForbidden, "upstream HTTP 403: access denied"},
	} {
		warmStatus.Store(tt.code)
		pulse, err := p.FetchUsage(ctx, warm, fresh)
		if err != nil || pulse.Status != tt.status || pulse.Error != tt.err {
			t.Errorf("upstream auth failure %d yielded pulse %+v, err = %v", tt.code, pulse, err)
		}
	}

	disableWarm.Store(true)
	warm = list(p)[0]
	stopped, err := p.FetchUsage(ctx, warm, fresh)
	if err != nil || stopped.State.Code != model.StateInactive || stopped.State.Severity != model.SeverityNeutral || len(stopped.Meters) != 1 || !stopped.UpdatedAt.Equal(first.UpdatedAt) || calls.Load() != 5 {
		t.Fatalf("disabled = %+v, err = %v, api-call requests = %d", stopped, err, calls.Load())
	}
	cp, err := p.FetchUsage(ctx, codex, fresh)
	if err != nil || cp.Tier != "plus" || cp.Status != model.StatusWarning || cp.AutoRefresh || calls.Load() != 6 {
		t.Fatalf("Codex = %+v, err = %v, api-call requests = %d", cp, err, calls.Load())
	}

	cfg.Accounts = config.AccountSelector{IDs: []string{"warm", "123"}, Filter: map[string]string{"provider": "CLAUDE"}}
	selected, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if accounts := list(selected); len(accounts) != 1 || accounts[0].ID != "warm" {
		t.Errorf("filtered accounts = %+v, want warm only", accounts)
	}
}
