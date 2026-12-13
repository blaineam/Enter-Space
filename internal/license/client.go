package license

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Client talks to the Licensing service. It holds no secret: everything it
// receives is verified offline against pinned public keys by the Manager.
type Client struct {
	Base string
	HTTP *http.Client
}

// NewClient builds a client for env.
func NewClient(env Env) *Client {
	return &Client{Base: env.BaseURL, HTTP: &http.Client{Timeout: 20 * time.Second}}
}

// APIError is an error answer from the service.
type APIError struct {
	Status int
	Code   string
}

func (e *APIError) Error() string { return fmt.Sprintf("licensing: %d %s", e.Status, e.Code) }

// Issued is a licence the service minted.
type Issued struct {
	Licence   string   `json:"licence"`
	Expires   int64    `json:"expires"`
	Features  []string `json:"features"`
	ID        string   `json:"id"`
	InstallID string   `json:"install_id,omitempty"`
	Installs  *struct {
		Used  int `json:"used"`
		Limit int `json:"limit"`
	} `json:"installs,omitempty"`
}

// Install is one machine holding a licence from a purchase.
type Install struct {
	InstallID string `json:"install_id"`
	App       string `json:"app"`
	Label     string `json:"label"`
	CreatedAt int64  `json:"created_at"`
	This      bool   `json:"this"`
}

// Installs is the answer to the installs list.
type Installs struct {
	Installs []Install `json:"installs"`
	Used     int       `json:"used"`
	Limit    int       `json:"limit"`
}

// ErrPending means the payment has not been confirmed yet; try again shortly.
var ErrPending = errors.New("payment not confirmed yet")

func (c *Client) do(ctx context.Context, method, path string, bearer string, in, out any) (int, error) {
	var body io.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.Base+path, body)
	if err != nil {
		return 0, err
	}
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode >= 400 {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(raw, &e)
		return resp.StatusCode, &APIError{resp.StatusCode, e.Error}
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			return resp.StatusCode, err
		}
	}
	return resp.StatusCode, nil
}

// Plan is one plan the service sells for Enter Space.
type Plan struct {
	Plan          string `json:"plan"`
	Kind          string `json:"kind"`     // subscription | one-time
	Interval      string `json:"interval"` // month | year | ""
	FreeTrialDays int    `json:"free_trial_days"`
	// PriceCents and Currency are what the service charges, for the plans
	// screen (the checkout page still shows the price again). Zero when the
	// service does not say.
	PriceCents int    `json:"price_cents"`
	Currency   string `json:"currency"`
}

// Plans lists what can be bought. It carries no prices: Checkout shows them.
func (c *Client) Plans(ctx context.Context) ([]Plan, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", c.Base+"/v1/plans/"+url.PathEscape(ServiceProduct), nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, &APIError{Status: resp.StatusCode}
	}
	var out struct {
		Plans []struct {
			Plan          string `json:"plan"`
			Kind          string `json:"kind"`
			Interval      string `json:"interval"`
			FreeTrialDays *int   `json:"free_trial_days"`
			PriceCents    *int   `json:"price_cents"`
			Currency      string `json:"currency"`
		} `json:"plans"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&out); err != nil {
		return nil, err
	}
	var ps []Plan
	for _, p := range out.Plans {
		pl := Plan{Plan: p.Plan, Kind: p.Kind, Interval: p.Interval, Currency: strings.ToUpper(p.Currency)}
		if p.PriceCents != nil && *p.PriceCents > 0 {
			pl.PriceCents = *p.PriceCents
		}
		if p.FreeTrialDays != nil {
			pl.FreeTrialDays = *p.FreeTrialDays
		}
		ps = append(ps, pl)
	}
	return ps, nil
}

// Checkout starts a purchase of plan and returns the page to open and the
// session to claim once it is paid. successURL must be on an allowed origin.
func (c *Client) Checkout(ctx context.Context, plan, successURL, cancelURL string) (checkoutURL, sessionID string, err error) {
	var out struct {
		URL       string `json:"url"`
		SessionID string `json:"session_id"`
	}
	_, err = c.do(ctx, "POST", "/v1/checkout", "", map[string]string{
		"product": ServiceProduct, "plan": plan, "success_url": successURL, "cancel_url": cancelURL,
	}, &out)
	if err != nil {
		return "", "", err
	}
	if !strings.HasPrefix(out.URL, "https://") || out.SessionID == "" {
		return "", "", errors.New("licensing: unexpected checkout answer")
	}
	return out.URL, out.SessionID, nil
}

// ClaimSession turns a paid (or trialing) checkout session into a licence for
// this install. ErrPending until the payment is confirmed. Every licence belongs
// to an install (the purchase allows 10).
func (c *Client) ClaimSession(ctx context.Context, sessionID, installID, label string) (Issued, error) {
	var out struct {
		Issued
		Status string `json:"status"`
	}
	code, err := c.do(ctx, "POST", "/v1/claim", "", map[string]string{"session_id": sessionID, "app": App, "install_id": installID, "label": label}, &out)
	if err != nil {
		return Issued{}, err
	}
	if code == http.StatusAccepted || out.Licence == "" {
		return Issued{}, ErrPending
	}
	return out.Issued, nil
}

// ClaimCode redeems a one-time code (Mac/iOS Lifetime owners) for this install.
func (c *Client) ClaimCode(ctx context.Context, code, installID, label string) (Issued, error) {
	var out Issued
	_, err := c.do(ctx, "POST", "/v1/claim", "", map[string]string{"code": strings.ToUpper(strings.TrimSpace(code)), "app": App, "install_id": installID, "label": label}, &out)
	if err == nil && out.Licence == "" {
		err = errors.New("licensing: no licence in the answer")
	}
	return out, err
}

// Refresh swaps a current licence for a fresh one.
func (c *Client) Refresh(ctx context.Context, licence string) (Issued, error) {
	var out Issued
	_, err := c.do(ctx, "POST", "/v1/licence/refresh", licence, map[string]string{"app": App}, &out)
	if err == nil && out.Licence == "" {
		err = errors.New("licensing: no licence in the answer")
	}
	return out, err
}

// Revocations fetches the signed revocation list (ESLR1.…).
func (c *Client) Revocations(ctx context.Context) (string, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", c.Base+"/v1/revocations/"+url.PathEscape(ServiceProduct), nil)
	if err != nil {
		return "", err
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", &APIError{Status: resp.StatusCode}
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return strings.TrimSpace(string(b)), err
}

// ListInstalls lists the machines using this purchase, authorised by this
// install's own licence.
func (c *Client) ListInstalls(ctx context.Context, licence string) (Installs, error) {
	var out Installs
	_, err := c.do(ctx, "POST", "/v1/installs", licence, map[string]string{}, &out)
	return out, err
}

// Unlink frees an install (this one, or another by id) from this licence.
func (c *Client) Unlink(ctx context.Context, licence, installID string) error {
	_, err := c.do(ctx, "POST", "/v1/unlink", licence, map[string]string{"install_id": installID}, nil)
	return err
}
