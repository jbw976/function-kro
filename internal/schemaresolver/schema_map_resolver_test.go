package schemaresolver

import (
	"testing"

	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/kube-openapi/pkg/validation/spec"
)

func TestSchemaMapResolverResolveSchema(t *testing.T) {
	gvk := schema.GroupVersionKind{Group: "example.org", Version: "v1", Kind: "Widget"}
	s := &spec.Schema{SchemaProps: spec.SchemaProps{Description: "Widget schema"}}
	r := NewSchemaMapResolver(map[schema.GroupVersionKind]*spec.Schema{gvk: s})

	cases := map[string]struct {
		gvk  schema.GroupVersionKind
		want *spec.Schema
	}{
		"Present": {
			gvk:  gvk,
			want: s,
		},
		"Missing": {
			gvk: schema.GroupVersionKind{Group: "example.org", Version: "v1", Kind: "Other"},
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			got, err := r.ResolveSchema(tc.gvk)
			if got != tc.want {
				t.Errorf("ResolveSchema(%v) schema = %p, want %p", tc.gvk, got, tc.want)
			}
			if err != nil {
				t.Errorf("ResolveSchema(%v) error = %v, want nil", tc.gvk, err)
			}
		})
	}
}
