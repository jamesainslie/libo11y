package main

import (
	"cmp"
	"encoding/json"
	"maps"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// mcpRegistryPath is the full spec registry snapshot embedded in go/o11ymcp.
const mcpRegistryPath = "go/o11ymcp/internal/registry/registry.json"

type mcpRegistryDoc struct {
	SpecVersion    string            `json:"spec_version"`
	SchemaURL      string            `json:"schema_url"`
	SemconvVersion string            `json:"semconv_version"`
	Versions       []string          `json:"versions"`
	Groups         []mcpGroup        `json:"groups"`
	Attributes     []mcpAttribute    `json:"attributes"`
	Events         []mcpEvent        `json:"events"`
	Metrics        []mcpMetric       `json:"metrics"`
	Spans          []mcpSpan         `json:"spans"`
	LegacyKeys     map[string]string `json:"legacy_keys,omitempty"`
}

type mcpGroup struct {
	ID          string            `json:"id"`
	Type        string            `json:"type"`
	DisplayName string            `json:"display_name,omitempty"`
	Name        string            `json:"name,omitempty"`
	MetricName  string            `json:"metric_name,omitempty"`
	Instrument  string            `json:"instrument,omitempty"`
	Unit        string            `json:"unit,omitempty"`
	Brief       string            `json:"brief,omitempty"`
	Stability   string            `json:"stability,omitempty"`
	Annotations map[string]string `json:"annotations,omitempty"`
	Attributes  []mcpGroupAttr    `json:"attributes,omitempty"`
}

type mcpGroupAttr struct {
	Name             string            `json:"name"`
	Ref              bool              `json:"ref,omitempty"`
	RequirementLevel string            `json:"requirement_level,omitempty"`
	RequirementNote  string            `json:"requirement_note,omitempty"`
	Type             string            `json:"type,omitempty"`
	Stability        string            `json:"stability,omitempty"`
	Brief            string            `json:"brief,omitempty"`
	Sensitivity      string            `json:"sensitivity,omitempty"`
	Cardinality      string            `json:"cardinality,omitempty"`
	Examples         []any             `json:"examples,omitempty"`
	EnumMembers      []mcpEnumMember   `json:"enum_members,omitempty"`
	Deprecated       *mcpDeprecation   `json:"deprecated,omitempty"`
	Annotations      map[string]string `json:"annotations,omitempty"`
}

type mcpAttribute struct {
	Name         string            `json:"name"`
	DefinedIn    string            `json:"defined_in,omitempty"`
	ReferencedIn []string          `json:"referenced_in,omitempty"`
	Type         string            `json:"type,omitempty"`
	Stability    string            `json:"stability,omitempty"`
	Brief        string            `json:"brief,omitempty"`
	Note         string            `json:"note,omitempty"`
	Sensitivity  string            `json:"sensitivity,omitempty"`
	Cardinality  string            `json:"cardinality,omitempty"`
	Tier         string            `json:"tier,omitempty"`
	Source       string            `json:"source,omitempty"`
	Role         string            `json:"role,omitempty"`
	Signals      string            `json:"signals,omitempty"`
	Forbidden    bool              `json:"forbidden,omitempty"`
	LegacyKey    string            `json:"legacy_key,omitempty"`
	Examples     []any             `json:"examples,omitempty"`
	EnumMembers  []mcpEnumMember   `json:"enum_members,omitempty"`
	Deprecated   *mcpDeprecation   `json:"deprecated,omitempty"`
	Annotations  map[string]string `json:"annotations,omitempty"`
}

type mcpEnumMember struct {
	ID         string          `json:"id"`
	Value      string          `json:"value"`
	Brief      string          `json:"brief,omitempty"`
	Note       string          `json:"note,omitempty"`
	Stability  string          `json:"stability,omitempty"`
	Deprecated *mcpDeprecation `json:"deprecated,omitempty"`
}

type mcpDeprecation struct {
	Reason    string `json:"reason,omitempty"`
	RenamedTo string `json:"renamed_to,omitempty"`
	Note      string `json:"note,omitempty"`
}

type mcpEvent struct {
	Name       string         `json:"name"`
	GroupID    string         `json:"group_id"`
	Brief      string         `json:"brief,omitempty"`
	Stability  string         `json:"stability,omitempty"`
	Attributes []mcpGroupAttr `json:"attributes,omitempty"`
}

type mcpMetric struct {
	Name       string         `json:"name"`
	GroupID    string         `json:"group_id"`
	Instrument string         `json:"instrument,omitempty"`
	Unit       string         `json:"unit,omitempty"`
	Brief      string         `json:"brief,omitempty"`
	Stability  string         `json:"stability,omitempty"`
	Attributes []mcpGroupAttr `json:"attributes,omitempty"`
}

type mcpSpan struct {
	ID         string         `json:"id"`
	Name       string         `json:"name"`
	Kind       string         `json:"kind,omitempty"`
	RUM        bool           `json:"rum,omitempty"`
	Brief      string         `json:"brief,omitempty"`
	Stability  string         `json:"stability,omitempty"`
	Attributes []mcpGroupAttr `json:"attributes,omitempty"`
}

// genMCPRegistry renders the complete spec registry snapshot as deterministic
// JSON for go/o11ymcp to embed.
func genMCPRegistry(m *model) (string, error) {
	history, err := schemaHistory(m.versions, m.specVersion)
	if err != nil {
		return "", err
	}

	sortedGroups := slices.Clone(m.groups)
	slices.SortFunc(sortedGroups, func(a, b group) int {
		return cmp.Compare(a.ID, b.ID)
	})

	attrsByName := map[string]*mcpAttribute{}
	ensureAttr := func(name string) *mcpAttribute {
		if a, ok := attrsByName[name]; ok {
			return a
		}
		a := &mcpAttribute{Name: name}
		attrsByName[name] = a
		return a
	}

	groups := make([]mcpGroup, 0, len(sortedGroups))
	var events []mcpEvent
	var metrics []mcpMetric
	var spans []mcpSpan

	for _, g := range sortedGroups {
		mg := mcpGroup{
			ID:          g.ID,
			Type:        g.Type,
			DisplayName: strings.TrimSpace(g.DisplayName),
			Name:        g.Name,
			MetricName:  g.MetricName,
			Instrument:  g.Instrument,
			Unit:        g.Unit,
			Brief:       cleanBrief(g.Brief),
			Stability:   g.Stability,
			Annotations: cloneNonEmptyMap(g.Annotations),
			Attributes:  make([]mcpGroupAttr, 0, len(g.Attributes)),
		}

		isForbidden := isForbiddenGroup(g)
		tier := ""
		if strings.HasPrefix(g.ID, "libo11y.resource.") {
			tier = strings.TrimPrefix(g.ID, "libo11y.resource.")
		}

		for _, a := range g.Attributes {
			name := a.name()
			reqLevel, reqNote := requirementDetail(a)
			examples := decodeExamples(a.Examples)
			members := decodeEnumMembers(a.Type)
			dep := decodeDeprecation(a.Deprecated)

			ga := mcpGroupAttr{
				Name:             name,
				Ref:              a.ID == "",
				RequirementLevel: reqLevel,
				RequirementNote:  reqNote,
				Stability:        a.Stability,
				Brief:            cleanBrief(a.Brief),
				Sensitivity:      a.Annotations["o11y.sensitivity"],
				Cardinality:      a.Annotations["o11y.cardinality"],
				Examples:         examples,
				EnumMembers:      members,
				Deprecated:       dep,
				Annotations:      cloneNonEmptyMap(a.Annotations),
			}
			if a.ID != "" {
				ga.Type = a.scalarType()
			} else if t := m.typeByName[name]; t != "" {
				ga.Type = t
			}
			if ga.Sensitivity == "" {
				ga.Sensitivity = m.classByName[name]
			}
			if ga.Cardinality == "" {
				ga.Cardinality = m.cardByName[name]
			}
			mg.Attributes = append(mg.Attributes, ga)

			entry := ensureAttr(name)
			if a.ID != "" {
				entry.DefinedIn = g.ID
				entry.Type = a.scalarType()
				entry.Stability = a.Stability
				if b := cleanBrief(a.Brief); b != "" {
					entry.Brief = b
				}
				if len(examples) > 0 {
					entry.Examples = examples
				}
				if len(members) > 0 {
					entry.EnumMembers = members
				}
				if dep != nil {
					entry.Deprecated = dep
				}
				if len(a.Annotations) > 0 {
					if entry.Annotations == nil {
						entry.Annotations = map[string]string{}
					}
					maps.Copy(entry.Annotations, a.Annotations)
				}
			} else {
				if !slices.Contains(entry.ReferencedIn, g.ID) {
					entry.ReferencedIn = append(entry.ReferencedIn, g.ID)
				}
				if entry.Brief == "" {
					entry.Brief = cleanBrief(a.Brief)
				}
				if entry.Stability == "" && a.Stability != "" {
					entry.Stability = a.Stability
				}
				if len(entry.Examples) == 0 && len(examples) > 0 {
					entry.Examples = examples
				}
				if len(entry.EnumMembers) == 0 && len(members) > 0 {
					entry.EnumMembers = members
				}
				if entry.Deprecated == nil && dep != nil {
					entry.Deprecated = dep
				}
				if len(a.Annotations) > 0 {
					if entry.Annotations == nil {
						entry.Annotations = map[string]string{}
					}
					for k, v := range a.Annotations {
						if _, exists := entry.Annotations[k]; !exists {
							entry.Annotations[k] = v
						}
					}
				}
			}
			if isForbidden {
				entry.Forbidden = true
			}
			if tier != "" && entry.Tier == "" {
				entry.Tier = tier
			}
			if src := a.Annotations["o11y.source"]; src != "" && entry.Source == "" {
				entry.Source = src
			}
			if role := a.Annotations["o11y.role"]; role != "" && entry.Role == "" {
				entry.Role = role
			}
			if sig := a.Annotations["o11y.signals"]; sig != "" && entry.Signals == "" {
				entry.Signals = sig
			}
			if leg := a.Annotations["o11y.legacy_key"]; leg != "" && entry.LegacyKey == "" {
				entry.LegacyKey = leg
			}
			if enumCSV := a.Annotations["o11y.enum"]; enumCSV != "" && len(entry.EnumMembers) == 0 {
				for val := range strings.SplitSeq(enumCSV, ",") {
					v := strings.TrimSpace(val)
					if v != "" {
						entry.EnumMembers = append(entry.EnumMembers, mcpEnumMember{ID: v, Value: v})
					}
				}
			}
		}

		groups = append(groups, mg)

		switch {
		case g.Type == "event":
			events = append(events, mcpEvent{
				Name:       g.Name,
				GroupID:    g.ID,
				Brief:      mg.Brief,
				Stability:  g.Stability,
				Attributes: mg.Attributes,
			})
		case g.Type == "metric":
			metrics = append(metrics, mcpMetric{
				Name:       g.MetricName,
				GroupID:    g.ID,
				Instrument: g.Instrument,
				Unit:       g.Unit,
				Brief:      mg.Brief,
				Stability:  g.Stability,
				Attributes: mg.Attributes,
			})
		case isRUMSpanGroup(g):
			spans = append(spans, mcpSpan{
				ID:         g.ID,
				Name:       g.Annotations["o11y.rum.span"],
				Kind:       g.Annotations["o11y.span.kind"],
				RUM:        true,
				Brief:      mg.Brief,
				Stability:  g.Stability,
				Attributes: mg.Attributes,
			})
		case strings.HasPrefix(g.ID, "libo11y.span."):
			spans = append(spans, mcpSpan{
				ID:         g.ID,
				Name:       g.Annotations["o11y.span.kind"],
				Kind:       g.Annotations["o11y.span.kind"],
				Brief:      mg.Brief,
				Stability:  g.Stability,
				Attributes: mg.Attributes,
			})
		}
	}

	attrNames := slices.Sorted(maps.Keys(attrsByName))
	attrs := make([]mcpAttribute, 0, len(attrNames))
	for _, name := range attrNames {
		a := attrsByName[name]
		if a.Sensitivity == "" {
			a.Sensitivity = m.classByName[name]
		}
		if a.Cardinality == "" {
			a.Cardinality = m.cardByName[name]
		}
		if a.Type == "" {
			a.Type = m.typeByName[name]
		}
		slices.Sort(a.ReferencedIn)
		if len(a.Annotations) == 0 {
			a.Annotations = nil
		}
		attrs = append(attrs, *a)
	}

	slices.SortFunc(events, func(a, b mcpEvent) int { return cmp.Compare(a.Name, b.Name) })
	slices.SortFunc(metrics, func(a, b mcpMetric) int { return cmp.Compare(a.Name, b.Name) })
	slices.SortFunc(spans, func(a, b mcpSpan) int { return cmp.Compare(a.ID, b.ID) })

	doc := mcpRegistryDoc{
		SpecVersion:    m.specVersion,
		SchemaURL:      m.schemaURL,
		SemconvVersion: m.semconvVersion,
		Versions:       history,
		Groups:         groups,
		Attributes:     attrs,
		Events:         events,
		Metrics:        metrics,
		Spans:          spans,
		LegacyKeys:     cloneNonEmptyMap(m.legacyKeys),
	}

	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return "", err
	}
	return string(raw) + "\n", nil
}

func cleanBrief(s string) string {
	return strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
}

func cloneNonEmptyMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	return maps.Clone(in)
}

func requirementDetail(a attr) (level, note string) {
	switch a.RequirementLevel.Kind {
	case yaml.ScalarNode:
		return a.RequirementLevel.Value, ""
	case yaml.MappingNode:
		if len(a.RequirementLevel.Content) >= 2 {
			return a.RequirementLevel.Content[0].Value, cleanBrief(a.RequirementLevel.Content[1].Value)
		}
		if len(a.RequirementLevel.Content) == 1 {
			return a.RequirementLevel.Content[0].Value, ""
		}
	}
	return "", ""
}

func decodeExamples(node yaml.Node) []any {
	if node.Kind == 0 {
		return nil
	}
	if node.Kind == yaml.SequenceNode {
		var list []any
		if err := node.Decode(&list); err == nil && len(list) > 0 {
			return list
		}
		return nil
	}
	var single any
	if err := node.Decode(&single); err == nil && single != nil {
		return []any{single}
	}
	return nil
}

func decodeEnumMembers(node yaml.Node) []mcpEnumMember {
	if node.Kind != yaml.MappingNode {
		return nil
	}
	var spec enumTypeSpec
	if err := node.Decode(&spec); err != nil || len(spec.Members) == 0 {
		return nil
	}
	out := make([]mcpEnumMember, 0, len(spec.Members))
	for _, mem := range spec.Members {
		var dep *mcpDeprecation
		if mem.Deprecated != nil {
			dep = &mcpDeprecation{
				Reason:    mem.Deprecated.Reason,
				RenamedTo: mem.Deprecated.RenamedTo,
				Note:      cleanBrief(mem.Deprecated.Note),
			}
		}
		out = append(out, mcpEnumMember{
			ID:         mem.ID,
			Value:      mem.Value,
			Brief:      cleanBrief(mem.Brief),
			Note:       cleanBrief(mem.Note),
			Stability:  mem.Stability,
			Deprecated: dep,
		})
	}
	return out
}

func decodeDeprecation(node yaml.Node) *mcpDeprecation {
	switch node.Kind {
	case yaml.ScalarNode:
		if s := cleanBrief(node.Value); s != "" {
			return &mcpDeprecation{Note: s}
		}
	case yaml.MappingNode:
		var spec deprecationSpec
		if err := node.Decode(&spec); err == nil {
			return &mcpDeprecation{
				Reason:    spec.Reason,
				RenamedTo: spec.RenamedTo,
				Note:      cleanBrief(spec.Note),
			}
		}
	}
	return nil
}
