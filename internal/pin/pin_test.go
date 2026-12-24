package pin

import (
	"strings"
	"testing"
)

func TestDefaultPin(t *testing.T) {
	p := Default()
	if p.Product != "wowf" || p.GameFolder != "_forever_" || p.Flavor != "wowf" || p.BuildID != 71619 {
		t.Errorf("default pin = %+v", p)
	}
}

// An install on a build this launcher pinned earlier is a plain Forever client; anything else is an overlay build.
func TestBlizzardBuilds(t *testing.T) {
	if !Blizzard(Default().BuildConfig) {
		t.Error("the pinned build isn't taken for Blizzard's")
	}
	if !Blizzard("9006ba6948388dd0d4a0578e64b8a92e") {
		t.Error("1.60.1.70790, an earlier pin, isn't taken for Blizzard's")
	}
	if !Blizzard("3627b099867bfde3e37a17cf44f69cdc") {
		t.Error("1.60.1.70938, an earlier pin, isn't taken for Blizzard's")
	}
	if !Blizzard("ad887adcf63b8746155dd40e1930b80f") {
		t.Error("1.60.1.70959, an earlier pin, isn't taken for Blizzard's")
	}
	if !Blizzard("3cd52a7a64f9bad078020b1e95af8a00") {
		t.Error("1.60.1.71091, an earlier pin, isn't taken for Blizzard's")
	}
	if !Blizzard("c92e92629e8cc3b3e5c28db0b6429cc4") {
		t.Error("1.60.1.71346, an earlier pin, isn't taken for Blizzard's")
	}
	if !Blizzard("8ef148828ac83e009f604e5db1c4eddb") {
		t.Error("1.60.1.71427, the pin before this one, isn't taken for Blizzard's")
	}
	if Blizzard("11111111111111111111111111111111") {
		t.Error("an unknown build config is taken for Blizzard's")
	}
	if v, ok := earlier[Default().BuildConfig]; ok {
		t.Errorf("the pinned build is also listed as an earlier one (%s)", v)
	}
	for key := range earlier {
		p := Default()
		p.BuildConfig = key
		if p.Check() != nil {
			t.Errorf("earlier build config %q is malformed", key)
		}
	}
}

func TestPinCheck(t *testing.T) {
	good := Default()
	for name, change := range map[string]func(*Pin){
		"short build key":   func(p *Pin) { p.BuildConfig = "9006ba69" },
		"bad CDN key":       func(p *Pin) { p.CDNConfig = strings.Repeat("z", 32) },
		"folder with slash": func(p *Pin) { p.GameFolder = "../x" },
		"folder dot-dot":    func(p *Pin) { p.GameFolder = ".." },
		"no flavor":         func(p *Pin) { p.Flavor = "" },
		"version mismatch":  func(p *Pin) { p.BuildID = 70862 },
		"no product":        func(p *Pin) { p.Product = "" },
	} {
		p := good
		change(&p)
		if p.Check() == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, err := Parse([]byte(`{"product": "wowf"}`)); err == nil {
		t.Error("incomplete pin file accepted")
	}
}
