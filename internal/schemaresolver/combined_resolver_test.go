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

type resolverFunc func(schema.GroupVersionKind) (*spec.Schema, error)

func (f resolverFunc) ResolveSchema(gvk schema.GroupVersionKind) (*spec.Schema, error) {
	return f(gvk)
}

func TestCombinedResolverResolveSchema(t *testing.T) {
	configMap := schema.GroupVersionKind{Version: "v1", Kind: "ConfigMap"}
	unknown := schema.GroupVersionKind{Group: "example.org", Version: "v1", Kind: "Unknown"}
	primarySchema := &spec.Schema{SchemaProps: spec.SchemaProps{Description: "primary"}}
	primaryErr := errors.New("primary resolver failed")
	core := newCoreResolver()

	cases := map[string]struct {
		reason        string
		gvk           schema.GroupVersionKind
		primary       resolver.SchemaResolver
		fallback      resolver.SchemaResolver
		wantPrimary   bool
		wantNonNil    bool
		wantErr       error
		wantFallbacks int
	}{
		"Primary": {
			reason:      "A primary schema takes precedence over a built-in schema.",
			gvk:         configMap,
			primary:     NewSchemaMapResolver(map[schema.GroupVersionKind]*spec.Schema{configMap: primarySchema}),
			fallback:    core,
			wantPrimary: true,
			wantNonNil:  true,
		},
		"BuiltInFallback": {
			reason:        "A missing primary schema falls back to the built-in ConfigMap schema.",
			gvk:           configMap,
			primary:       NewSchemaMapResolver(nil),
			fallback:      core,
			wantNonNil:    true,
			wantFallbacks: 1,
		},
		"NeitherResolves": {
			reason:  "A nil schema from both resolvers is returned without error.",
			gvk:     unknown,
			primary: NewSchemaMapResolver(nil),
			fallback: resolverFunc(func(schema.GroupVersionKind) (*spec.Schema, error) {
				return nil, nil
			}),
			wantFallbacks: 1,
		},
		"BuiltInNotFound": {
			reason:        "An unknown GVK propagates the built-in resolver's not-found error.",
			gvk:           unknown,
			primary:       NewSchemaMapResolver(nil),
			fallback:      core,
			wantErr:       resolver.ErrSchemaNotFound,
			wantFallbacks: 1,
		},
		"PrimaryError": {
			reason: "A primary error is returned without trying the fallback.",
			gvk:    configMap,
			primary: resolverFunc(func(schema.GroupVersionKind) (*spec.Schema, error) {
				return nil, primaryErr
			}),
			fallback: core,
			wantErr:  primaryErr,
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fallbacks := 0
			r := &combinedResolver{
				primary: tc.primary,
				fallback: resolverFunc(func(gvk schema.GroupVersionKind) (*spec.Schema, error) {
					fallbacks++
					return tc.fallback.ResolveSchema(gvk)
				}),
			}
			got, err := r.ResolveSchema(tc.gvk)

			if diff := cmp.Diff(tc.wantNonNil, got != nil); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want non-nil, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantPrimary, got == primarySchema); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want primary schema, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantErr, err, cmpopts.EquateErrors()); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want err, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantFallbacks, fallbacks); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want fallback calls, +got:\n%s", tc.reason, diff)
			}
		})
	}
}
