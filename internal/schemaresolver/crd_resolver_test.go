package schemaresolver

import (
	"reflect"
	"testing"

	kroschema "github.com/kubernetes-sigs/kro/pkg/graph/schema"
	extv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

func TestNewCRDSchemaResolver(t *testing.T) {
	gvk := schema.GroupVersionKind{Group: "example.org", Version: "v1", Kind: "Widget"}
	crd := &extv1.CustomResourceDefinition{
		Spec: extv1.CustomResourceDefinitionSpec{
			Group: "example.org",
			Names: extv1.CustomResourceDefinitionNames{Kind: "Widget"},
			Versions: []extv1.CustomResourceDefinitionVersion{{
				Name:   "v1",
				Served: true,
				Schema: &extv1.CustomResourceValidation{OpenAPIV3Schema: &extv1.JSONSchemaProps{
					Type: "object",
					Properties: map[string]extv1.JSONSchemaProps{
						"metadata": {Type: "object"},
						"spec":     {Type: "string"},
					},
				}},
			}},
		},
	}
	cases := map[string]struct {
		crds       []*extv1.CustomResourceDefinition
		wantSchema bool
	}{
		"ServedVersion": {
			crds:       []*extv1.CustomResourceDefinition{crd},
			wantSchema: true,
		},
		"NilCRD": {
			crds:       []*extv1.CustomResourceDefinition{nil, crd},
			wantSchema: true,
		},
		"NilVersionSchema": {
			crds: []*extv1.CustomResourceDefinition{{Spec: extv1.CustomResourceDefinitionSpec{
				Group: "example.org", Names: extv1.CustomResourceDefinitionNames{Kind: "Widget"},
				Versions: []extv1.CustomResourceDefinitionVersion{{Name: "v1", Served: true}},
			}}},
		},
		"NilOpenAPISchema": {
			crds: []*extv1.CustomResourceDefinition{{Spec: extv1.CustomResourceDefinitionSpec{
				Group: "example.org", Names: extv1.CustomResourceDefinitionNames{Kind: "Widget"},
				Versions: []extv1.CustomResourceDefinitionVersion{{Name: "v1", Served: true, Schema: &extv1.CustomResourceValidation{}}},
			}}},
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			resolver, err := NewCRDSchemaResolver(tc.crds)
			if err != nil {
				t.Fatalf("NewCRDSchemaResolver() error: %v", err)
			}
			got, err := resolver.ResolveSchema(gvk)
			if err != nil {
				t.Fatalf("ResolveSchema(%v) error: %v", gvk, err)
			}
			if (got != nil) != tc.wantSchema {
				t.Fatalf("ResolveSchema(%v) returned schema = %t, want %t", gvk, got != nil, tc.wantSchema)
			}
			if got == nil {
				return
			}
			if len(got.Type) != 1 || got.Type[0] != "object" || len(got.Properties["spec"].Type) != 1 || got.Properties["spec"].Type[0] != "string" {
				t.Errorf("ResolveSchema(%v) did not preserve the CRD schema types", gvk)
			}
			if !reflect.DeepEqual(got.Properties["metadata"], kroschema.ObjectMetaSchema) {
				t.Errorf("ResolveSchema(%v) metadata does not match the full ObjectMeta schema", gvk)
			}
		})
	}
}
