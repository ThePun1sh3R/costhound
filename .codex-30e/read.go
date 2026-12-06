package main

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

func main() {
	if os.Args[1] == "search" {
		pattern := regexp.MustCompile(os.Args[2])
		for _, root := range os.Args[3:] {
			filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
				if err != nil || entry.IsDir() || strings.HasSuffix(path, "_test.go") {
					return nil
				}
				if ext := filepath.Ext(path); ext != ".go" && ext != ".py" {
					return nil
				}
				data, err := os.ReadFile(path)
				if err != nil {
					return err
				}
				for i, line := range strings.Split(string(data), "\n") {
					if pattern.MatchString(line) {
						fmt.Printf("%s:%d: %s\n", path, i+1, line)
					}
				}
				return nil
			})
		}
		return
	}
	for _, path := range os.Args[1:] {
		if path == "--" {
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			continue
		}
		fmt.Printf("\n--- %s ---\n%s\n", path, strings.TrimRight(string(data), "\n"))
	}
}
