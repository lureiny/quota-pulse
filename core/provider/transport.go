package provider

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/lureiny/quota-pulse/core/netstat"
)

// AuthScheme 描述一个 provider 的鉴权方式。不同平台 header 不同:
//
//	sub2api: Header="x-api-key",    Prefix=""
//	one-api: Header="Authorization", Prefix="Bearer "
//	new-api: 同 one-api,外加 Extra{"New-Api-User": "<id>"}
type AuthScheme struct {
	Header string
	Prefix string
	Token  string
	Extra  map[string]string
}

func (a AuthScheme) apply(r *http.Request) {
	if a.Header != "" && a.Token != "" {
		r.Header.Set(a.Header, a.Prefix+a.Token)
	}
	for k, v := range a.Extra {
		r.Header.Set(k, v)
	}
}

// Envelope 是 sub2api 的统一响应信封:{ code, message, data }。
type Envelope struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data"`
}

// Client 是带 ETag 条件请求与连接复用的 HTTP 客户端,供各 provider 复用。
// net/http 默认自动处理 gzip 与 keep-alive。
type Client struct {
	BaseURL string
	Auth    AuthScheme
	HTTP    *http.Client
	Label   string // 实例名(调试采样按此分实例;由 app 在算出去重实例名后回填)

	mu    sync.Mutex
	cache map[string]cacheEntry // path -> 上次 etag + data(供 304 复用)
}

type cacheEntry struct {
	etag string
	data json.RawMessage
}

// NewClient 构造客户端。baseURL 末尾斜杠会被去掉。
// proxyURL 为空 = 直连(不读 HTTP_PROXY 等环境变量);非空必须是
// http:// / https:// / socks5://(可带 user:pass@),socks5h:// 归一为 socks5
// (Go 的 socks5 本就是远端 DNS,等价 curl 的 socks5h)。非法值返回 error。
func NewClient(baseURL string, auth AuthScheme, proxyURL string) (*Client, error) {
	proxy, err := parseProxyURL(proxyURL)
	if err != nil {
		return nil, err
	}
	transport := &http.Transport{
		MaxIdleConns:        32,
		MaxIdleConnsPerHost: 8,
		IdleConnTimeout:     90 * time.Second,
	}
	if proxy != nil {
		// net/http 原生支持 http/https/socks5 代理 scheme(无第三方依赖)。
		transport.Proxy = http.ProxyURL(proxy)
	}
	return &Client{
		BaseURL: strings.TrimRight(baseURL, "/"),
		Auth:    auth,
		HTTP: &http.Client{
			Timeout:   20 * time.Second,
			Transport: transport,
		},
		cache: make(map[string]cacheEntry),
	}, nil
}

// parseProxyURL 校验并归一代理 URL。空串 → (nil, nil) 表示直连。
func parseProxyURL(raw string) (*url.URL, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, nil
	}
	u, err := url.Parse(raw)
	if err != nil {
		return nil, fmt.Errorf("invalid proxy %q: %w", raw, err)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme == "socks5h" {
		scheme = "socks5" // Go 的 socks5 即远端 DNS(= curl 的 socks5h)
	}
	switch scheme {
	case "http", "https", "socks5":
	default:
		return nil, fmt.Errorf("invalid proxy %q: 仅支持 http/https/socks5(socks5h)协议", raw)
	}
	if u.Host == "" {
		return nil, fmt.Errorf("invalid proxy %q: 缺少主机(host:port)", raw)
	}
	u.Scheme = scheme
	return u, nil
}

// GetData 发起 GET、解开信封、返回 data 原始字节。
//
// 304 处理(无论 useETag 与否——有的服务端/中间层即便没收到条件头也会回 304):
//   - 命中 304 且本地有缓存 → 直接返回上次的 data(几乎零流量);
//   - 命中 304 但本地无缓存(冷启动遇到中间层缓存)→ 去条件头、加 no-cache
//     强制回源重试一次,避免「304 → 空响应 → 报错 → 页面加载不出来」。
func (c *Client) GetData(ctx context.Context, path string, useETag bool) (json.RawMessage, error) {
	data, status, err := c.doOnce(ctx, path, useETag, false)
	if err != nil {
		return nil, err
	}
	if status == http.StatusNotModified {
		c.mu.Lock()
		prev, ok := c.cache[path]
		c.mu.Unlock()
		if ok && len(prev.data) > 0 {
			return prev.data, nil
		}
		// 冷 304:无缓存可复用 → 强制回源一次(绕过中间层缓存)。
		data, status, err = c.doOnce(ctx, path, false, true)
		if err != nil {
			return nil, err
		}
		if status == http.StatusNotModified {
			return nil, fmt.Errorf("GET %s -> 304 但无可用缓存", path)
		}
	}
	return data, nil
}

// DoRaw 发起 JSON 请求并返回未解信封的响应体,不使用 ETag 缓存。
func (c *Client) DoRaw(ctx context.Context, method, path string, body []byte) ([]byte, error) {
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := c.newRequest(ctx, method, path, reader)
	if err != nil {
		return nil, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	data, _, _, err := c.doRequest(req, path, false)
	return data, err
}

// doOnce 发一次请求并解信封。成功返回 (data, 状态码, nil);
// 命中 304 返回 (nil, 304, nil) 交由上层决定;其余错误照常返回。
//
//	conditional=true  且有上次 etag → 带 If-None-Match;
//	forceFresh=true                 → 带 Cache-Control: no-cache 强制回源。
func (c *Client) doOnce(ctx context.Context, path string, conditional, forceFresh bool) (json.RawMessage, int, error) {
	req, err := c.newRequest(ctx, http.MethodGet, path, nil)
	if err != nil {
		return nil, 0, err
	}

	if conditional {
		c.mu.Lock()
		prev, ok := c.cache[path]
		c.mu.Unlock()
		if ok && prev.etag != "" {
			req.Header.Set("If-None-Match", prev.etag)
		}
	}
	if forceFresh {
		req.Header.Set("Cache-Control", "no-cache")
		req.Header.Set("Pragma", "no-cache")
	}

	body, status, etag, err := c.doRequest(req, path, true)
	if err != nil || status == http.StatusNotModified {
		return nil, status, err
	}

	var env Envelope
	if err := json.Unmarshal(body, &env); err != nil {
		return nil, status, fmt.Errorf("decode envelope: %w", err)
	}
	if env.Code != 0 {
		return nil, status, fmt.Errorf("api error code=%d: %s", env.Code, env.Message)
	}

	// 缓存 data(+ etag,如有)供后续 304 复用。对所有路径都缓存,
	// 这样 useETag=false 的用量接口遇到 304 也能拿回上次的值。
	c.mu.Lock()
	c.cache[path] = cacheEntry{etag: etag, data: env.Data}
	c.mu.Unlock()
	return env.Data, status, nil
}

func (c *Client) newRequest(ctx context.Context, method, path string, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, c.BaseURL+path, body)
	if err != nil {
		return nil, err
	}
	c.Auth.apply(req)
	req.Header.Set("Accept", "application/json")
	return req, nil
}

func (c *Client) doRequest(req *http.Request, path string, allowNotModified bool) (body []byte, status int, etag string, err error) {
	// 调试采样开启时接管内容编码:自己声明 gzip 使 net/http 不再透明解压,
	// 从而量到「真实压缩后网络字节」(wire),再自行解压得到「数据量」(payload)。
	// 关闭时逐字走原路径(Go 自动 gzip + 自动解压),仅一次原子读的开销。
	dbg := netstat.Enabled()
	if dbg {
		req.Header.Set("Accept-Encoding", "gzip")
	}

	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, 0, "", err
	}
	defer resp.Body.Close()

	if allowNotModified && resp.StatusCode == http.StatusNotModified {
		if dbg {
			netstat.Record(c.Label, path, 0, 0, resp.StatusCode) // 304:响应体≈0 字节
		}
		return nil, resp.StatusCode, "", nil
	}

	body, err = io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, resp.StatusCode, "", err
	}
	if dbg {
		wire := len(body) // 接管编码后 body 即网络原始字节(可能是 gzip 流)
		if strings.EqualFold(resp.Header.Get("Content-Encoding"), "gzip") {
			if gr, gzErr := gzip.NewReader(bytes.NewReader(body)); gzErr == nil {
				if dec, dErr := io.ReadAll(io.LimitReader(gr, 32<<20)); dErr == nil {
					body = dec
				}
				_ = gr.Close()
			}
		}
		netstat.Record(c.Label, path, wire, len(body), resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, resp.StatusCode, "", fmt.Errorf("%s %s -> %d: %s", req.Method, path, resp.StatusCode, snippet(body))
	}
	if allowNotModified {
		etag = resp.Header.Get("ETag")
	}
	return body, resp.StatusCode, etag, nil
}

func snippet(b []byte) string {
	const max = 200
	s := strings.TrimSpace(string(b))
	if len(s) > max {
		return s[:max] + "…"
	}
	return s
}
