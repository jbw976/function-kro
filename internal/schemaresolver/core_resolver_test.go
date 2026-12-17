package schemaresolver

import (
	"testing"

	"github.com/google/go-cmp/cmp"
	appsv1 "k8s.io/api/apps/v1"
	"k8s.io/apiextensions-apiserver/pkg/generated/openapi"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/kube-openapi/pkg/common"
	"k8s.io/kube-openapi/pkg/validation/spec"

	"github.com/crossplane-contrib/function-kro/schemas"
)

func TestMergedOpenAPIDefinitions(t *testing.T) {
	ref := func(path string) spec.Ref { return spec.MustCreateRef("#/definitions/" + path) }
	merged := mergedOpenAPIDefinitions(ref)

	cases := map[string]struct {
		reason string
		key    string
		source map[string]common.OpenAPIDefinition
	}{
		"ObjectMeta": {
			reason: "Definitions from apiextensions-apiserver are included.",
			key:    metav1.ObjectMeta{}.OpenAPIModelName(),
			source: openapi.GetOpenAPIDefinitions(ref),
		},
		"Deployment": {
			reason: "Definitions from the generated schemas are included.",
			key:    appsv1.Deployment{}.OpenAPIModelName(),
			source: schemas.GetOpenAPIDefinitions(ref),
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			want, ok := tc.source[tc.key]
			if !ok {
				t.Fatalf("%s\nSource definition %q not found", tc.reason, tc.key)
			}
			got, ok := merged[tc.key]
			if !ok {
				t.Fatalf("%s\nMerged definition %q not found", tc.reason, tc.key)
			}
			if diff := cmp.Diff(want, got, cmp.Comparer(func(a, b spec.Ref) bool {
				return a.String() == b.String()
			})); diff != "" {
				t.Errorf("%s\nmergedOpenAPIDefinitions(...): -want, +got:\n%s", tc.reason, diff)
			}
		})
	}
}
