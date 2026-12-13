package api

import (
	"context"
	"maps"
	"slices"
	"strings"
	"testing"

	"github.com/oapi-codegen/oapi-codegen/v2/pkg/util"
)

// TestDocumentCoversTheAPI checks openapi.yaml against the endpoints the
// service serves to the app (docs/service.md, "Endpoints"), with the statuses
// each one answers. Bugger's report routes are not in it: Bugger 2.0.0 fixes
// their format.
func TestDocumentCoversTheAPI(t *testing.T) {
	doc, err := util.LoadSwagger("openapi.yaml")
	if err != nil {
		t.Fatal(err)
	}
	if err := doc.Validate(context.Background()); err != nil {
		t.Fatalf("the document isn't valid OpenAPI: %v", err)
	}

	want := map[string][]string{
		"GET /healthz":                  {"200"},
		"GET /v1/auth/status":           {"200"},
		"POST /v1/auth/code":            {"200", "400", "403", "409", "413", "415", "429", "502", "503"},
		"PUT /v1/devices/{id}":          {"204", "400", "413", "415", "500", "503"},
		"DELETE /v1/devices/{id}":       {"204", "400", "500", "503"},
		"POST /v1/mute":                 {"204", "400", "413", "415", "500", "503"},
		"GET /v1/notified":              {"200", "400", "500", "503"},
		"PUT /v1/snoozes/{threadId}":    {"204", "400", "413", "415", "500", "503"},
		"DELETE /v1/snoozes/{threadId}": {"204", "400", "500", "503"},
		"GET /v1/snoozes":               {"200", "500", "503"},
	}
	wantTags := map[string]bool{"health": true, "auth": true, "push": true, "snooze": true}

	got := map[string][]string{}
	operationIDs := map[string]bool{}
	for path, item := range doc.Paths.Map() {
		for method, op := range item.Operations() {
			key := method + " " + path
			got[key] = slices.Sorted(maps.Keys(op.Responses.Map()))

			if op.OperationID == "" || operationIDs[op.OperationID] {
				t.Errorf("%s: operationId %q is missing or repeated", key, op.OperationID)
			}
			operationIDs[op.OperationID] = true
			if len(op.Tags) != 1 || !wantTags[op.Tags[0]] {
				t.Errorf("%s: tags %v, want one of health, auth, push or snooze", key, op.Tags)
			}

			for status, resp := range op.Responses.Map() {
				if strings.HasPrefix(status, "2") {
					continue
				}
				// Every refusal is {"error": "<reason>"}.
				media := resp.Value.Content.Get("application/json")
				if media == nil || media.Schema == nil || media.Schema.Ref != "#/components/schemas/Error" {
					t.Errorf("%s %s: the body isn't the Error schema", key, status)
				}
			}
		}
	}

	for key, statuses := range want {
		if !slices.Equal(got[key], statuses) {
			t.Errorf("%s: statuses %v, want %v", key, got[key], statuses)
		}
	}
	for key := range got {
		if _, ok := want[key]; !ok {
			t.Errorf("%s is in the document but not in this test", key)
		}
	}
}
