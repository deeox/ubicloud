// Package client is the Go client of the Clover internal API, generated
// from ../openapi.yml. Run "go generate" here after changing that file.
// tools/go.mod pins the generator, apart from this module's dependencies.
package client

//go:generate go tool -modfile=tools/go.mod oapi-codegen -config oapi-codegen.yml ../openapi.yml
