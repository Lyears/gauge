package providers

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/abcdlsj/gauge/internal/model"
)

func TestParseCommandCode(t *testing.T) {
	body := []byte(`{"credits":{"monthlyCredits":120,"purchasedCredits":5},
	 "windowLimits":{"fiveHour":{"used":10,"cap":40,"resetAt":1763452800000},
	                 "weekly":{"used":90,"cap":100,"resetAt":0}}}`)
	snaps, err := parseCommandCode(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(snaps) != 2 {
		t.Fatalf("snaps = %d", len(snaps))
	}
	plan := snaps[0]
	if len(plan.Series) != 2 || plan.Series[0].Remaining != 75 || plan.Series[1].Remaining != 10 {
		t.Fatalf("series = %+v", plan.Series)
	}
	if plan.Series[0].ResetAt == nil || plan.Series[1].ResetAt != nil {
		t.Fatalf("reset handling wrong: %+v", plan.Series)
	}
	if plan.Remaining != 10 {
		t.Fatalf("headline = %v, want the tightest window", plan.Remaining)
	}
	if snaps[1].Remaining != 125 {
		t.Fatalf("credits = %v", snaps[1].Remaining)
	}
}

func TestParseCommandCodePayAsYouGo(t *testing.T) {
	if _, err := parseCommandCode([]byte(`{"windowLimits":{}}`)); err == nil {
		t.Fatal("want an error without windows or credits")
	}
}

func TestParseOpenDesign(t *testing.T) {
	body := []byte(`{"balanceUsd":0.993,"codingPlan":{"windows":[
	  {"durationSeconds":18000,"usedCredits":0,"limitCredits":100,"resetsAt":"2026-11-18T07:46:41Z"},
	  {"durationSeconds":604800,"usedCredits":16.23,"limitCredits":100,"resetsAt":"2026-11-19T06:46:41Z"},
	  {"durationSeconds":60,"usedCredits":1,"limitCredits":0}]}}`)
	snaps, err := parseOpenDesign(body)
	if err != nil {
		t.Fatal(err)
	}
	plan := snaps[0]
	if len(plan.Series) != 2 || plan.Series[0].Label != "5-hour" || plan.Series[1].Label != "Weekly" {
		t.Fatalf("series = %+v", plan.Series)
	}
	if plan.Series[1].ResetAt == nil {
		t.Fatal("reset not parsed")
	}
	if snaps[1].Unit != "USD" || snaps[1].Remaining != 0.993 {
		t.Fatalf("balance = %+v", snaps[1])
	}
}

func TestParseOpenDesignStringNumbers(t *testing.T) {
	body := []byte(`{"balanceUsd":"0.993","codingPlan":{"windows":[
	  {"durationSeconds":"18000","usedCredits":"25","limitCredits":"100","resetsAt":"2026-11-18T07:46:41.123Z"}]}}`)
	snaps, err := parseOpenDesign(body)
	if err != nil {
		t.Fatal(err)
	}
	if snaps[0].Series[0].Remaining != 75 || snaps[0].Series[0].ResetAt == nil {
		t.Fatalf("window = %+v", snaps[0].Series[0])
	}
	if snaps[1].Remaining != 0.993 {
		t.Fatalf("balance = %v", snaps[1].Remaining)
	}
}

func TestCommandCodePreservesFailedSlotAsStaleAndMaps429(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Header.Get("Authorization") {
		case "Bearer key-1":
			_, _ = w.Write([]byte(`{"windowLimits":{"fiveHour":{"used":10,"cap":100,"resetAt":0}}}`))
		case "Bearer key-2":
			http.Error(w, "expired", http.StatusUnauthorized)
		case "Bearer key-429":
			http.Error(w, "slow down", http.StatusTooManyRequests)
		default:
			http.Error(w, "unexpected", http.StatusInternalServerError)
		}
	}))
	defer srv.Close()

	_ = d.Store.Set(ctx, "commandcode_endpoint", srv.URL)
	_ = d.Store.Set(ctx, "commandcode_api_key", "key-1")
	_ = d.Store.Set(ctx, "commandcode_api_key_2", "key-2")
	_ = d.Store.PutSnapshots(ctx, "commandcode", []model.Snapshot{
		{Provider: "commandcode", Metric: "plan", Label: "Plan", Remaining: 90, Status: model.StatusOK},
		{Provider: "commandcode", Metric: "plan@2", Label: "Plan", Remaining: 70, Status: model.StatusOK},
	})

	snaps, err := (CommandCode{}).Collect(ctx, d)
	if err != nil {
		t.Fatalf("Collect err = %v", err)
	}
	var gotSlot1, gotSlot2 *model.Snapshot
	for i := range snaps {
		switch snaps[i].Metric {
		case "plan":
			gotSlot1 = &snaps[i]
		case "plan@2":
			gotSlot2 = &snaps[i]
		}
	}
	if gotSlot1 == nil || gotSlot1.Status != model.StatusOK {
		t.Fatalf("slot 1 = %+v, want ok", gotSlot1)
	}
	if gotSlot2 == nil || gotSlot2.Status != model.StatusExpiredAuth {
		t.Fatalf("slot 2 = %+v, want preserved with expired_auth", gotSlot2)
	}

	// HTTP 429 maps to ErrRateLimited.
	d2 := newTestDeps(t)
	_ = d2.Store.Set(ctx, "commandcode_endpoint", srv.URL)
	_ = d2.Store.Set(ctx, "commandcode_api_key", "key-429")
	if _, err := (CommandCode{}).Collect(ctx, d2); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("429 err = %v, want ErrRateLimited", err)
	}
}

func TestOpenDesignPreservesFailedSlotAsStale(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer od-2" {
			http.Error(w, "boom", http.StatusInternalServerError)
			return
		}
		if r.URL.Path == "/api/v1/workspaces/current" {
			_, _ = w.Write([]byte(`{"activeWorkspaceId":"ws1"}`))
			return
		}
		_, _ = w.Write([]byte(`{"balanceUsd":1.5,"codingPlan":{"windows":[{"durationSeconds":18000,"usedCredits":20,"limitCredits":100}]}}`))
	}))
	defer srv.Close()

	_ = d.Store.Set(ctx, "opendesign_api_url", srv.URL)
	_ = d.Store.Set(ctx, "opendesign_control_key", "od-1")
	_ = d.Store.Set(ctx, "opendesign_control_key_2", "od-2")
	_ = d.Store.PutSnapshots(ctx, "opendesign", []model.Snapshot{
		{Provider: "opendesign", Metric: "plan", Label: "Design Plan", Remaining: 80, Status: model.StatusOK},
		{Provider: "opendesign", Metric: "plan@2", Label: "Design Plan", Remaining: 60, Status: model.StatusOK},
	})

	snaps, err := (OpenDesign{}).Collect(ctx, d)
	if err != nil {
		t.Fatalf("Collect err = %v", err)
	}
	var gotSlot2 *model.Snapshot
	for i := range snaps {
		if snaps[i].Metric == "plan@2" {
			gotSlot2 = &snaps[i]
		}
	}
	if gotSlot2 == nil || gotSlot2.Status != model.StatusError {
		t.Fatalf("slot 2 = %+v, want preserved with error status", gotSlot2)
	}
}
