package schemaresolver

import (
	"errors"
	"testing"

	"github.com/google/go-cmp/cmp"
	"github.com/google/go-cmp/cmp/cmpopts"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apiserver/pkg/cel/openapi/resolver"
	"k8s.io/kube-openapi/pkg/validation/spec"
)

type testResolver struct {
	schema *spec.Schema
	err    error
}

func (r testResolver) ResolveSchema(schema.GroupVersionKind) (*spec.Schema, error) {
	return r.schema, r.err
}

type countingResolver struct {
	resolver.SchemaResolver
	calls int
}

func (r *countingResolver) ResolveSchema(gvk schema.GroupVersionKind) (*spec.Schema, error) {
	r.calls++
	return r.SchemaResolver.ResolveSchema(gvk)
}

func TestCombinedResolverResolveSchema(t *testing.T) {
	configMap := schema.GroupVersionKind{Version: "v1", Kind: "ConfigMap"}
	unknown := schema.GroupVersionKind{Group: "example.org", Version: "v1", Kind: "Unknown"}
	primarySchema := &spec.Schema{SchemaProps: spec.SchemaProps{Description: "primary"}}
	primaryErr := errors.New("primary error")
	core := newCoreResolver()

	cases := map[string]struct {
		reason        string
		gvk           schema.GroupVersionKind
		primary       resolver.SchemaResolver
		fallback      resolver.SchemaResolver
		wantSchema    bool
		wantPrimary   bool
		wantErr       error
		wantFallbacks int
	}{
		"Primary": {
			reason:      "The primary schema takes precedence over a built-in schema.",
			gvk:         configMap,
			primary:     NewSchemaMapResolver(map[schema.GroupVersionKind]*spec.Schema{configMap: primarySchema}),
			fallback:    core,
			wantSchema:  true,
			wantPrimary: true,
		},
		"BuiltInFallback": {
			reason:        "A built-in schema is returned when the primary does not know the GVK.",
			gvk:           configMap,
			primary:       testResolver{},
			fallback:      core,
			wantSchema:    true,
			wantFallbacks: 1,
		},
		"NeitherResolves": {
			reason:        "A nil result from both resolvers is returned without error.",
			gvk:           unknown,
			primary:       testResolver{},
			fallback:      testResolver{},
			wantFallbacks: 1,
		},
		"UnknownBuiltIn": {
			reason:        "An unknown GVK returns the built-in resolver's error.",
			gvk:           unknown,
			primary:       testResolver{},
			fallback:      core,
			wantErr:       resolver.ErrSchemaNotFound,
			wantFallbacks: 1,
		},
		"PrimaryError": {
			reason:   "A primary error is returned without calling the fallback.",
			gvk:      configMap,
			primary:  testResolver{err: primaryErr},
			fallback: core,
			wantErr:  primaryErr,
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fallback := &countingResolver{SchemaResolver: tc.fallback}
			r := &combinedResolver{primary: tc.primary, fallback: fallback}
			got, err := r.ResolveSchema(tc.gvk)

			if diff := cmp.Diff(tc.wantSchema, got != nil); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want schema, +got schema:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantPrimary, got == primarySchema); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want primary schema, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantErr, err, cmpopts.EquateErrors()); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want err, +got err:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantFallbacks, fallback.calls); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want fallback calls, +got:\n%s", tc.reason, diff)
			}
		})
	}
}
