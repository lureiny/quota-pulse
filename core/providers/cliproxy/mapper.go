package cliproxy

import (
	"cmp"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/lureiny/quota-pulse/core/model"
)

func accountState(a authFile) *model.AccountState {
	switch {
	case a.Disabled:
		return &model.AccountState{Code: model.StateInactive, Severity: model.SeverityNeutral}
	case a.Status == "error":
		return &model.AccountState{Code: model.StateError, Severity: model.SeverityDanger, Reason: a.StatusMessage}
	case a.Unavailable:
		return &model.AccountState{
			Code:     model.StateTempUnschedulable,
			Severity: model.SeverityWarning,
			Reason:   a.StatusMessage,
			ResetsAt: parseReset(a.NextRetryAfter),
		}
	default:
		return &model.AccountState{Code: model.StateOK, Severity: model.SeverityOK}
	}
}

func parseReset(raw string) *time.Time {
	if raw == "" {
		return nil
	}
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return nil
	}
	return &t
}

func rollingMeter(id, label string, percent float64, reset *time.Time, now time.Time) model.Meter {
	util := percent / 100
	m := model.Meter{
		ID:          id,
		Label:       label,
		Kind:        model.KindRollingWindow,
		Unit:        model.UnitPercent,
		Utilization: &util,
		ResetsAt:    reset,
	}
	if reset != nil && reset.After(now) {
		secs := int64(reset.Sub(now) / time.Second)
		m.RemainingSecs = &secs
	}
	return m
}

func (u claudeUsage) meters(now time.Time) []model.Meter {
	var meters []model.Meter
	add := func(id, label string, window *claudeWindow) {
		if window != nil && window.Utilization != nil {
			meters = append(meters, rollingMeter(id, label, *window.Utilization, parseReset(window.ResetsAt), now))
		}
	}
	add("five_hour", "5h", u.FiveHour)
	add("seven_day", "7d", u.SevenDay)
	add("seven_day_sonnet", "7d Sonnet", u.SevenDaySonnet)
	add("seven_day_opus", "7d Opus", u.SevenDayOpus)

	// Fable 优先使用模型作用域窗口;同名窗口优先取生效中的一条。
	var fable *claudeScopedLimit
	for i := range u.Limits {
		limit := &u.Limits[i]
		if limit.Kind != "weekly_scoped" || limit.Percent == nil {
			continue
		}
		name := strings.ToLower(limit.Scope.Model.DisplayName)
		if name != "fable" && name != "fable 5" {
			continue
		}
		if fable == nil || limit.IsActive {
			fable = limit
		}
		if limit.IsActive {
			break
		}
	}
	if fable != nil {
		meters = append(meters, rollingMeter("seven_day_fable", "7d Fable", *fable.Percent, parseReset(fable.ResetsAt), now))
	} else if w := u.Iguana; w != nil && w.LimitDollars == nil && w.UsedDollars == nil && w.RemainingDollars == nil {
		add("seven_day_fable", "7d Fable", &w.claudeWindow)
	}
	return meters
}

func (u codexUsage) meters(now time.Time) []model.Meter {
	limits := cmp.Or(u.RateLimit, u.RateLimitCamel)
	if limits == nil {
		return nil
	}
	reached := cmp.Or(limits.LimitReached, limits.LimitReachedCamel)
	blocked := reached != nil && *reached || limits.Allowed != nil && !*limits.Allowed
	var meters []model.Meter
	add := func(w *codexWindow, id, label string) {
		if w == nil {
			return
		}
		var percent float64
		if used := cmp.Or(w.UsedPercent, w.UsedPercentCamel); used != nil {
			percent = *used
		} else if blocked {
			percent = 100
		} else {
			return
		}
		const day = 24 * 60 * 60
		switch seconds := cmp.Or(w.LimitWindowSeconds, w.LimitWindowSecondsCamel); {
		case seconds == 5*60*60:
			id, label = "five_hour", "5h"
		case seconds == 7*day:
			id, label = "seven_day", "7d"
		case seconds >= 28*day && seconds <= 31*day:
			id, label = "monthly", "30d"
		}
		var reset *time.Time
		if at := cmp.Or(w.ResetAt, w.ResetAtCamel); at > 0 {
			t := time.Unix(at, 0)
			reset = &t
		} else if after := cmp.Or(w.ResetAfterSeconds, w.ResetAfterSecondsCamel); after != nil {
			t := now.Add(time.Duration(*after) * time.Second)
			reset = &t
		}
		meters = append(meters, rollingMeter(id, label, percent, reset, now))
	}
	add(cmp.Or(limits.Primary, limits.PrimaryCamel), "five_hour", "5h")
	add(cmp.Or(limits.Secondary, limits.SecondaryCamel), "seven_day", "7d")
	return meters
}

func meterStatus(meters []model.Meter) model.Status {
	status := model.StatusOK
	for _, meter := range meters {
		switch util := *meter.Utilization; {
		case util >= 1:
			return model.StatusRateLimited
		case util >= 0.8:
			status = model.StatusWarning
		}
	}
	return status
}

func upstreamError(status int, body []byte) error {
	var fields struct {
		Error   json.RawMessage `json:"error"`
		Message string          `json:"message"`
	}
	var nested struct {
		Message string `json:"message"`
	}
	var plain string
	if json.Unmarshal(body, &fields) == nil && len(fields.Error) != 0 {
		if fields.Error[0] == '{' {
			_ = json.Unmarshal(fields.Error, &nested)
		} else if fields.Error[0] == '"' {
			_ = json.Unmarshal(fields.Error, &plain)
		}
	}
	msg := cmp.Or(strings.TrimSpace(nested.Message), strings.TrimSpace(plain), strings.TrimSpace(fields.Message))
	if msg == "" {
		msg = strings.TrimSpace(string(body))
	}
	const max = 200
	if len(msg) > max {
		msg = msg[:max] + "…"
	}
	if msg == "" {
		return fmt.Errorf("upstream HTTP %d", status)
	}
	return fmt.Errorf("upstream HTTP %d: %s", status, msg)
}
