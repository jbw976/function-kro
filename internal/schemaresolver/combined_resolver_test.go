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

	cases := map[string]struct {
		reason        string
		gvk           schema.GroupVersionKind
		primary       *spec.Schema
		primaryErr    error
		emptyFallback bool
		wantSchema    bool
		wantPrimary   bool
		wantFallback  bool
		wantErr       error
	}{
		"Primary": {
			reason:      "A primary schema takes precedence over a built-in schema",
			gvk:         configMap,
			primary:     primarySchema,
			wantSchema:  true,
			wantPrimary: true,
		},
		"Fallback": {
			reason:       "A built-in schema is returned when the primary has no schema",
			gvk:          configMap,
			wantSchema:   true,
			wantFallback: true,
		},
		"Unknown": {
			reason:        "A nil result from both resolvers is returned without error",
			gvk:           unknown,
			emptyFallback: true,
			wantFallback:  true,
		},
		"UnknownBuiltIn": {
			reason:       "The built-in resolver reports an unknown GVK",
			gvk:          unknown,
			wantFallback: true,
			wantErr:      resolver.ErrSchemaNotFound,
		},
		"PrimaryError": {
			reason:     "A primary error is returned without trying the fallback",
			gvk:        configMap,
			primaryErr: primaryErr,
			wantErr:    primaryErr,
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fallbackCalled := false
			core := newCoreResolver()
			r := &combinedResolver{
				primary: resolverFunc(func(schema.GroupVersionKind) (*spec.Schema, error) {
					return tc.primary, tc.primaryErr
				}),
				fallback: resolverFunc(func(gvk schema.GroupVersionKind) (*spec.Schema, error) {
					fallbackCalled = true
					if tc.emptyFallback {
						return nil, nil
					}
					return core.ResolveSchema(gvk)
				}),
			}

			got, err := r.ResolveSchema(tc.gvk)
			if diff := cmp.Diff(tc.wantSchema, got != nil); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want schema present, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantPrimary, got != nil && got == primarySchema); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want primary schema, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantFallback, fallbackCalled); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want fallback called, +got:\n%s", tc.reason, diff)
			}
			if diff := cmp.Diff(tc.wantErr, err, cmpopts.EquateErrors()); diff != "" {
				t.Errorf("%s\nResolveSchema(...): -want err, +got err:\n%s", tc.reason, diff)
			}
		})
	}
}
