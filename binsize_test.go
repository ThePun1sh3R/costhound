package main

import (
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// The Go linker drops the methods a program never calls, unless the program
// can look a method up by name at run time. One text/template use did that
// once and made the release binary almost three times as big, because every
// operation of every cloud SDK client stayed in (docs/dev/binary-size.md).
// These two tests keep it from coming back. They build nothing.

var reflectMethodCall = regexp.MustCompile(`\.(MethodByName|Methods?)\(`)

// No non-test Go file of this repo imports a template package or calls a
// reflect method lookup (Method, Methods, MethodByName).
func TestNoRuntimeMethodLookupInOwnCode(t *testing.T) {
	fset := token.NewFileSet()
	err := filepath.WalkDir(".", func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if name := d.Name(); path != "." && (strings.HasPrefix(name, ".") || name == "dist" || name == "bin" || name == "testdata") {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		src, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		f, err := parser.ParseFile(fset, path, src, parser.ImportsOnly)
		if err != nil {
			return err
		}
		for _, imp := range f.Imports {
			if p := strings.Trim(imp.Path.Value, `"`); p == "text/template" || p == "html/template" {
				t.Errorf("%s imports %s: it turns off the linker's unused-method pruning and bloats the binary; fill placeholders with plain string code", path, p)
			}
		}
		for i, line := range strings.Split(string(src), "\n") {
			if code, _, _ := strings.Cut(line, "//"); reflectMethodCall.MatchString(code) {
				t.Errorf("%s:%d calls a method lookup (%s): if it is reflect's, it turns off the linker's unused-method pruning and bloats the binary", path, i+1, strings.TrimSpace(line))
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

// No package the binary links, in either build, is a template package: a
// dependency must not bring one in either.
func TestNoTemplatePackageInTheBinary(t *testing.T) {
	goBin, err := exec.LookPath("go")
	if err != nil {
		t.Skip("the go command isn't on PATH")
	}
	for _, tags := range []string{"", "pro"} {
		out, err := exec.Command(goBin, "list", "-deps", "-tags", tags, ".").Output()
		if err != nil {
			t.Fatalf("go list -deps -tags %q: %v", tags, err)
		}
		for _, pkg := range strings.Fields(string(out)) {
			if pkg == "text/template" || pkg == "html/template" {
				t.Errorf("the binary (tags %q) links %s: it turns off the linker's unused-method pruning and bloats the binary; find the importer with: go list -deps -tags %q -f '{{.ImportPath}} {{.Imports}}' . | grep %s", tags, pkg, tags, pkg)
			}
		}
	}
}
