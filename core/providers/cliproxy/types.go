package cliproxy

import (
	"cmp"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
)

// stringOrNumber 兼容旧版返回的数字索引,按原文保留数字精度。
type stringOrNumber string

func (s *stringOrNumber) UnmarshalJSON(data []byte) error {
	switch {
	case string(data) == "null":
		*s = ""
	case data[0] == '"':
		var value string
		if err := json.Unmarshal(data, &value); err != nil {
			return err
		}
		*s = stringOrNumber(value)
	case data[0] == '-' || data[0] >= '0' && data[0] <= '9':
		*s = stringOrNumber(data)
	default:
		return fmt.Errorf("expected string or number")
	}
	return nil
}

type authFileList struct {
	Files []authFile `json:"files"`
}

type authFile struct {
	AuthIndex      stringOrNumber `json:"auth_index"`
	Name           string         `json:"name"`
	Provider       *string        `json:"provider"`
	Type           string         `json:"type"`
	Label          string         `json:"label"`
	Email          string         `json:"email"`
	Status         string         `json:"status"`
	StatusMessage  string         `json:"status_message"`
	Disabled       bool           `json:"disabled"`
	Unavailable    bool           `json:"unavailable"`
	NextRetryAfter string         `json:"next_retry_after"`
	codexAuthFields
	Metadata   codexAuthFields `json:"metadata"`
	Attributes codexAuthFields `json:"attributes"`
}

type codexAccountFields struct {
	AccountID      stringOrNumber `json:"chatgpt_account_id"`
	AccountIDCamel stringOrNumber `json:"chatgptAccountId"`
}

func (f codexAccountFields) accountID() string {
	return cmp.Or(strings.TrimSpace(string(f.AccountID)), strings.TrimSpace(string(f.AccountIDCamel)))
}

type codexAuthFields struct {
	codexAccountFields
	TokenAccountID codexTokenID `json:"id_token"`
}

func (a authFile) codexAccountID() string {
	for _, fields := range [...]codexAuthFields{a.codexAuthFields, a.Metadata, a.Attributes} {
		if id := fields.accountID(); id != "" {
			return id
		}
	}
	return string(cmp.Or(a.TokenAccountID, a.Metadata.TokenAccountID, a.Attributes.TokenAccountID))
}

// codexTokenID 只保留账号 ID,不在 DTO 中保留 id_token 或其它令牌。
type codexTokenID string

func (id *codexTokenID) UnmarshalJSON(data []byte) error {
	if data[0] == '"' {
		var token string
		if err := json.Unmarshal(data, &token); err != nil {
			return err
		}
		_, rest, ok := strings.Cut(token, ".")
		if !ok {
			return nil
		}
		payload, _, ok := strings.Cut(rest, ".")
		if !ok {
			return nil
		}
		decoded, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(payload, "="))
		if err != nil {
			return nil
		}
		data = decoded
	}
	var claims struct {
		codexAccountFields
		Nested codexAccountFields `json:"https://api.openai.com/auth"`
	}
	if json.Unmarshal(data, &claims) == nil {
		*id = codexTokenID(cmp.Or(claims.accountID(), claims.Nested.accountID()))
	}
	return nil
}

type apiCallRequest struct {
	AuthIndex string            `json:"auth_index"`
	Method    string            `json:"method"`
	URL       string            `json:"url"`
	Header    map[string]string `json:"header"`
}

type apiCallResponse struct {
	StatusCode int             `json:"status_code"`
	Body       json.RawMessage `json:"body"`
}

func (r apiCallResponse) payload() ([]byte, error) {
	if len(r.Body) == 0 || string(r.Body) == "null" {
		return nil, nil
	}
	if r.Body[0] == '"' {
		var text string
		if err := json.Unmarshal(r.Body, &text); err != nil {
			return nil, err
		}
		return []byte(text), nil
	}
	return r.Body, nil
}

type claudeWindow struct {
	Utilization *float64 `json:"utilization"`
	ResetsAt    string   `json:"resets_at"`
}

type claudeLegacyFable struct {
	claudeWindow
	LimitDollars     json.RawMessage `json:"limit_dollars"`
	UsedDollars      json.RawMessage `json:"used_dollars"`
	RemainingDollars json.RawMessage `json:"remaining_dollars"`
}

type claudeScopedLimit struct {
	Kind     string   `json:"kind"`
	Percent  *float64 `json:"percent"`
	ResetsAt string   `json:"resets_at"`
	IsActive bool     `json:"is_active"`
	Scope    struct {
		Model struct {
			DisplayName string `json:"display_name"`
		} `json:"model"`
	} `json:"scope"`
}

type claudeUsage struct {
	FiveHour       *claudeWindow       `json:"five_hour"`
	SevenDay       *claudeWindow       `json:"seven_day"`
	SevenDayOpus   *claudeWindow       `json:"seven_day_opus"`
	SevenDaySonnet *claudeWindow       `json:"seven_day_sonnet"`
	Iguana         *claudeLegacyFable  `json:"iguana_necktie"`
	Limits         []claudeScopedLimit `json:"limits"`
}

type codexUsage struct {
	PlanType       string          `json:"plan_type"`
	PlanTypeCamel  string          `json:"planType"`
	RateLimit      *codexRateLimit `json:"rate_limit"`
	RateLimitCamel *codexRateLimit `json:"rateLimit"`
}

type codexRateLimit struct {
	Allowed           *bool        `json:"allowed"`
	LimitReached      *bool        `json:"limit_reached"`
	LimitReachedCamel *bool        `json:"limitReached"`
	Primary           *codexWindow `json:"primary_window"`
	PrimaryCamel      *codexWindow `json:"primaryWindow"`
	Secondary         *codexWindow `json:"secondary_window"`
	SecondaryCamel    *codexWindow `json:"secondaryWindow"`
}

type codexWindow struct {
	UsedPercent             *float64 `json:"used_percent"`
	UsedPercentCamel        *float64 `json:"usedPercent"`
	LimitWindowSeconds      int64    `json:"limit_window_seconds"`
	LimitWindowSecondsCamel int64    `json:"limitWindowSeconds"`
	ResetAfterSeconds       *int64   `json:"reset_after_seconds"`
	ResetAfterSecondsCamel  *int64   `json:"resetAfterSeconds"`
	ResetAt                 int64    `json:"reset_at"`
	ResetAtCamel            int64    `json:"resetAt"`
}
