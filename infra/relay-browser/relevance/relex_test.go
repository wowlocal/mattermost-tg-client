package relevance

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"strings"
	"testing"
)

func readJSON(t *testing.T, path string, v any) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, v); err != nil {
		t.Fatal(err)
	}
}

// Every compiled spec of the conformance suite is valid: the validator accepts what the reference compiles.
func TestScenarioSpecsValidate(t *testing.T) {
	var data struct {
		Specs map[string]json.RawMessage `json:"specs"`
	}
	readJSON(t, "vectors/scenarios.json", &data)
	if len(data.Specs) != 24 {
		t.Fatalf("%d specs", len(data.Specs))
	}
	for id, spec := range data.Specs {
		if err := ValidateSpec(spec); err != nil {
			t.Errorf("%s: %v", id, err)
		}
	}
}

func TestOperatorVectorsValidate(t *testing.T) {
	var data struct {
		Cases []struct {
			ID   string          `json:"id"`
			IR   json.RawMessage `json:"ir"`
			Spec struct {
				Lets map[string]json.RawMessage `json:"lets"`
			} `json:"spec"`
			Want map[string]any `json:"want"`
		} `json:"cases"`
		Specs []struct {
			ID       string          `json:"id"`
			Group    string          `json:"group"`
			Compiled json.RawMessage `json:"compiled"`
		} `json:"specs"`
	}
	readJSON(t, "vectors/operators.json", &data)
	for _, c := range data.Cases {
		lets := map[string]any{}
		for k := range c.Spec.Lets {
			lets[k] = true
		}
		v, _ := decode(c.IR)
		err := checkExpr(v, builtins(lets), c.ID)
		if c.ID == "unknown-function" {
			if err == nil || !strings.Contains(err.Error(), "unknown function pow()") {
				t.Errorf("pow() validated: %v", err)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", c.ID, err)
		}
	}
	for _, s := range data.Specs {
		err := ValidateSpec(s.Compiled)
		if s.Group == "fail_open" {
			if err == nil {
				t.Errorf("%s validated", s.ID)
			}
		} else if err != nil {
			t.Errorf("%s: %v", s.ID, err)
		}
	}
}

func TestSpecProblems(t *testing.T) {
	cases := map[string]string{
		`{"v":2,"rules":[]}`: "IR version",
		`{"v":1}`:            "rules is a list",
		`{"v":1,"rules":[{"id":"a","when":["nope",1]}]}`:                                      "unknown function nope()",
		`{"v":1,"rules":[{"id":"a","when":["since"]}]}`:                                       "since takes 1 to 1 arguments",
		`{"v":1,"rules":[{"id":"a","when":["var","x"]}]}`:                                     `unknown name "x"`,
		`{"v":1,"lets":{"x":1},"rules":[{"id":"a","when":["var","x"]}]}`:                      "",
		`{"v":1,"rules":[{"id":"a","when":true},{"id":"a","when":true}]}`:                     "own id",
		`{"v":1,"rules":[{"id":"a","when":true,"do":"maybe"}]}`:                               `"do"`,
		`{"v":1,"rules":[{"id":"a","when":true,"priority":101}]}`:                             "priority is 0 to 100",
		`{"v":1,"rules":[{"id":"a","when":true,"size":"xl"}]}`:                                "size",
		`{"v":1,"rules":[{"id":"a","when":{"x":1}}]}`:                                         "not an object",
		`{"v":1,"rules":[{"id":"a","when":["map","k"]}]}`:                                     "pairs",
		`{"v":1,"rules":[{"id":"a","when":true,"reason":["x",{"ir":["var","nope"]}]}]}`:       `unknown name "nope"`,
		`{"v":1,"rules":[],"group":{"id":"g","pick":"worst"}}`:                                "pick",
		`{"v":1,"rules":[],"track":{"s":{"kind":"flow"}}}`:                                    "stock",
		`{"v":1,"rules":[{"id":"a","when":["get",["var","data"],"x"],"priority":["+",1,2]}]}`: "",
		`{"v":1.5,"rules":[]}`:                                    "IR version",
		`{"v":1,"rules":[],"group":{"id":"g","max":1e300}}`:       "max is a whole number",
		`{"v":1,"rules":[],"group":{"id":"g","max":2.5}}`:         "max is a whole number",
		`{"v":1,"rules":[],"group":{"id":"g","pick":1}}`:          "pick",
		`{"v":1,"rules":[],"group":{"id":"g","order":"first"}}`:   "order is a number",
		`{"v":1,"rules":[],"group":{"id":"g","max":3,"order":2}}`: "",
		`{"v":1,"rules":[],"otherwise":5}`:                        "otherwise is an object",
		`{"v":1,"rules":[],"otherwise":null}`:                     "otherwise is an object",
		`{"v":1,"rules":[]} {"v":2}`:                              "not JSON",
		`{"v":1,"rules":[],"v":2}`:                                "not JSON",
		`{"v":1,"rules":[{"id":"a","when":{"x":1,"x":2}}]}`:       "not JSON",
		`{"v":1,"lets":{"now":1},"rules":[]}`:                     "built-in name",
		`{"v":1,"rules":[{"id":"a","when":true,"recheck":0}]}`:    "recheck",
	}
	for src, want := range cases {
		err := ValidateSpec([]byte(src))
		if want == "" {
			if err != nil {
				t.Errorf("%s: %v", src, err)
			}
			continue
		}
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: want %q, got %v", src, want, err)
		}
	}
	// Depth and node limits.
	deep := `true`
	for i := 0; i < 20; i++ {
		deep = `["!",` + deep + `]`
	}
	if err := ValidateSpec([]byte(`{"v":1,"rules":[{"id":"a","when":` + deep + `}]}`)); err == nil || !strings.Contains(err.Error(), "deeper") {
		t.Errorf("depth: %v", err)
	}
	wide := `["list"` + strings.Repeat(`,["neg",1]`, 150) + `]`
	if err := ValidateSpec([]byte(`{"v":1,"rules":[{"id":"a","when":` + wide + `}]}`)); err == nil || !strings.Contains(err.Error(), "nodes") {
		t.Errorf("nodes: %v", err)
	}
	many := `{"v":1,"rules":[` + strings.TrimSuffix(strings.Repeat(`{"id":"r","when":true},`, 13), ",") + `]}`
	if err := ValidateSpec([]byte(many)); err == nil {
		t.Errorf("13 rules validated")
	}
}

func TestScenes(t *testing.T) {
	ok := `{"v":1,"lets":{},"scenes":[{"id":"morning","name":"Morning","when":["&&",["==",["var","daypart"],"morning"],["!",["var","is_weekend"]]],"priority":72,
		"slots":[{"widget":"weather","size":"m"},{"widget":"commute"}]}],"otherwise":{"slots":"all"}}`
	if err := ValidateScenes([]byte(ok)); err != nil {
		t.Fatal(err)
	}
	for src, want := range map[string]string{
		`{"v":1,"scenes":[{"id":"a","when":true,"slots":"some"}]}`:                    "slots",
		`{"v":1,"scenes":[{"id":"a","when":true,"slots":[{"size":"m"}]}]}`:            "names its widget",
		`{"v":1,"scenes":[{"id":"a","when":["zzz"],"slots":[]}]}`:                     "unknown function",
		`{"v":1,"scenes":[{"id":"a","when":true,"slots":[]},{"id":"a","when":true}]}`: "own id",
	} {
		if err := ValidateScenes([]byte(src)); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: want %q, got %v", src, want, err)
		}
	}
}

func TestLock(t *testing.T) {
	source := []byte(`{"widgets":{"buy":{"rules":[]}}}`)
	sum := sha256.Sum256(source)
	lock := `{"v":1,"ir":1,"compiler":"relex-py/1.0.0","source_sha256":"` + hex.EncodeToString(sum[:]) + `",
		"widgets":{"buy":{"hash":"abc","spec":{"v":1,"track":{},"lets":{},"rules":[{"id":"r","when":true,"do":"show"}],"otherwise":{"id":"otherwise","do":"show"},"group":null}}},
		"icon":{"hash":"def","spec":{"v":1,"rules":[]}}}`
	info, err := ValidateLock([]byte(lock), source, []string{"buy", "status"})
	if err != nil {
		t.Fatal(err)
	}
	if len(info.Widgets) != 1 || info.Widgets[0] != "buy" || !info.Icon {
		t.Fatalf("%+v", info)
	}
	if _, err := ValidateLock([]byte(lock), []byte(`{"widgets":{}}`), nil); err == nil || !strings.Contains(err.Error(), "source_sha256") {
		t.Fatalf("stale lock: %v", err)
	}
	if _, err := ValidateLock([]byte(lock), source, []string{"status"}); err == nil || !strings.Contains(err.Error(), `no widget "buy"`) {
		t.Fatalf("unknown widget: %v", err)
	}
	if _, err := ValidateLock([]byte(strings.Replace(lock, `"ir":1`, `"ir":2`, 1)), source, nil); err == nil {
		t.Fatal("ir 2 validated")
	}
	bad := strings.Replace(lock, `"when":true`, `"when":["pow",2,3]`, 1)
	if _, err := ValidateLock([]byte(bad), source, nil); err == nil || !strings.Contains(err.Error(), "widgets.buy.spec.rules[0].when") {
		t.Fatalf("bad IR: %v", err)
	}
}

func TestLibraryIsComplete(t *testing.T) {
	if Lib.IR != 1 || len(Lib.Functions) < 40 || len(Lib.Operators) != 18 || Lib.Limits["ir_nodes"] != 200 {
		t.Fatalf("%+v", Lib)
	}
}

func TestDecodeDuplicateKeys(t *testing.T) {
	for src, ok := range map[string]bool{
		`{"a":1,"b":{"a":1},"c":[{"a":1},{"a":2}]}`: true,
		`{"a":{"x":1,"y":{"x":2}},"b":[]}`:          true,
		`{"a":1,"a":1}`:                             false,
		`{"a":{"x":1,"x":2}}`:                       false,
		`[{"k":1},{"k":2,"k":3}]`:                   false,
		`{"a":[1,2],"b":{},"a":0}`:                  false,
		`1 2`:                                       false,
	} {
		if _, err := decode([]byte(src)); (err == nil) != ok {
			t.Errorf("%s: %v", src, err)
		}
	}
}
