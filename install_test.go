package main

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The installer tests run install.sh offline: a stand-in curl (or wget)
// serves the release files from a local folder and logs every URL it was
// asked for, and PATH holds only the tools the installer needs, so a case
// can leave gunzip or sha256sum out.

const installTag = "v9.9.9"

// fakeCurl understands the one form install.sh uses: curl -fsSL URL -o DEST.
const fakeCurl = `#!/bin/sh
url=
out=
while [ $# -gt 0 ]; do
	case "$1" in
		-o) out=$2; shift ;;
		-*) ;;
		*) url=$1 ;;
	esac
	shift
done
echo "$url" >> "$FIXTURE_LOG"
f="$FIXTURE_DIR/${url##*/}"
[ -f "$f" ] || exit 22
cp "$f" "$out"
`

// fakeBinary stands in for the costhound binary; the installer runs it with
// -version as its last step.
const fakeBinary = "#!/bin/sh\necho \"costhound " + installTag + " (fixture)\"\n"

func installAsset(t *testing.T) string {
	t.Helper()
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		t.Skipf("install.sh doesn't support %s", runtime.GOOS)
	}
	if runtime.GOARCH != "amd64" && runtime.GOARCH != "arm64" {
		t.Skipf("install.sh doesn't support %s", runtime.GOARCH)
	}
	return "costhound_" + installTag + "_" + runtime.GOOS + "_" + runtime.GOARCH
}

// fakeWget understands the one form install.sh uses: wget -qO DEST URL.
// Like the real one, it leaves an empty DEST behind when the download fails.
const fakeWget = `#!/bin/sh
url=
out=
while [ $# -gt 0 ]; do
	case "$1" in
		-qO) out=$2; shift ;;
		-*) ;;
		*) url=$1 ;;
	esac
	shift
done
echo "$url" >> "$FIXTURE_LOG"
: > "$out"
f="$FIXTURE_DIR/${url##*/}"
[ -f "$f" ] || exit 8
cp "$f" "$out"
`

// brokenGunzip is a gunzip that is installed but can't unpack anything.
const brokenGunzip = "#!/bin/sh\necho 'gunzip: broken' >&2\nexit 1\n"

// installTools says what a case's PATH folder holds besides the basics.
type installTools struct {
	noGunzip     bool // no gunzip at all
	brokenGunzip bool // a gunzip that always fails
	noSha256sum  bool // only shasum, as on macOS
	wget         bool // wget instead of curl
}

// installToolDir builds the PATH folder: links to the real tools plus the
// stand-in curl or wget.
func installToolDir(t *testing.T, o installTools) string {
	t.Helper()
	dir := t.TempDir()
	write := func(name, script string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	link := func(name string, optional bool) bool {
		p, err := exec.LookPath(name)
		if err != nil {
			if !optional {
				t.Skipf("%s isn't installed", name)
			}
			return false
		}
		if err := os.Symlink(p, filepath.Join(dir, name)); err != nil {
			t.Fatal(err)
		}
		return true
	}
	for _, name := range []string{"uname", "tr", "mktemp", "awk", "head", "rm", "mkdir", "cp", "chmod", "cat", "sed", "grep"} {
		link(name, false)
	}
	switch {
	case o.brokenGunzip:
		write("gunzip", brokenGunzip)
	case !o.noGunzip:
		// gunzip is a shell wrapper around gzip on many systems.
		link("gunzip", false)
		link("gzip", false)
	}
	link("install", true)
	link("perl", true) // shasum is a perl script
	if o.noSha256sum {
		if !link("shasum", true) {
			// No real shasum here: a stand-in that takes shasum's arguments.
			real, err := exec.LookPath("sha256sum")
			if err != nil {
				t.Skip("neither sha256sum nor shasum is installed")
			}
			write("shasum", "#!/bin/sh\n[ \"$1\" = -a ] && [ \"$2\" = 256 ] || exit 2\nshift 2\nexec "+real+" \"$@\"\n")
		}
	} else if a, b := link("sha256sum", true), link("shasum", true); !a && !b {
		t.Skip("neither sha256sum nor shasum is installed")
	}
	if o.wget {
		write("wget", fakeWget)
	} else {
		write("curl", fakeCurl)
	}
	return dir
}

func gzipBytes(t *testing.T, b []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	if _, err := w.Write(b); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func sumLine(b []byte, name string) string {
	return fmt.Sprintf("%x  %s\n", sha256.Sum256(b), name)
}

func TestInstallScript(t *testing.T) {
	asset := installAsset(t)
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("sh isn't installed")
	}
	script, err := filepath.Abs("install.sh")
	if err != nil {
		t.Fatal(err)
	}

	raw := []byte(fakeBinary)
	gz := gzipBytes(t, raw)
	other := gzipBytes(t, []byte("#!/bin/sh\necho tampered\n"))
	otherPlatform := sumLine([]byte("x"), "costhound_"+installTag+"_plan9_mips")
	const wrong = "0000000000000000000000000000000000000000000000000000000000000000"

	cases := []struct {
		name     string
		files    map[string][]byte // the release's files, SHA256SUMS included
		tools    installTools
		shell    string // "" = sh
		wantOK   bool
		wantGets []string // file names asked for, in order
		wantErr  string   // part of stderr when the install must fail
	}{
		{
			name: "gz asset is preferred, checked and unpacked",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(otherPlatform + sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
		},
		{
			name: "older release without a gz asset installs the plain binary",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(otherPlatform + sumLine(raw, asset)),
			},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset},
		},
		{
			name: "gz listed but not downloadable falls back to the plain binary",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz", asset},
		},
		{
			name: "no gunzip installs the plain binary",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{noGunzip: true},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset},
		},
		{
			name: "gz that gunzip can't unpack falls back to the plain binary",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{brokenGunzip: true},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz", asset},
		},
		{
			name: "gz that gunzip can't unpack and a bad plain binary refuses",
			files: map[string][]byte{
				asset:         []byte("#!/bin/sh\necho tampered\n"),
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{brokenGunzip: true},
			wantGets: []string{"SHA256SUMS", asset + ".gz", asset},
			wantErr:  "checksum mismatch for " + asset,
		},
		{
			name: "zsh runs the script: gz asset",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(otherPlatform + sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			shell:    "zsh",
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
		},
		{
			name: "zsh runs the script: bad checksum refuses",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + wrong + "  " + asset + ".gz\n"),
			},
			shell:    "zsh",
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
			wantErr:  "checksum mismatch for " + asset + ".gz",
		},
		{
			name: "shasum only: gz asset",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{noSha256sum: true},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
		},
		{
			name: "shasum only: bad checksum refuses",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(wrong + "  " + asset + "\n"),
			},
			tools:    installTools{noSha256sum: true},
			wantGets: []string{"SHA256SUMS", asset},
			wantErr:  "checksum mismatch for " + asset,
		},
		{
			name: "wget instead of curl: gz asset",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{wget: true},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
		},
		{
			name: "wget instead of curl: gz listed but not downloadable falls back",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(sumLine(raw, asset) + sumLine(gz, asset+".gz")),
			},
			tools:    installTools{wget: true},
			wantOK:   true,
			wantGets: []string{"SHA256SUMS", asset + ".gz", asset},
		},
		{
			name: "bad checksum of the gz asset refuses, with no fallback",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + wrong + "  " + asset + ".gz\n"),
			},
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
			wantErr:  "checksum mismatch for " + asset + ".gz",
		},
		{
			name: "gz that unpacks to a different binary refuses",
			files: map[string][]byte{
				asset:         raw,
				asset + ".gz": other,
				"SHA256SUMS":  []byte(sumLine(raw, asset) + sumLine(other, asset+".gz")),
			},
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
			wantErr:  "checksum mismatch for " + asset + ";",
		},
		{
			name: "gz without a line for the binary itself refuses",
			files: map[string][]byte{
				asset + ".gz": gz,
				"SHA256SUMS":  []byte(sumLine(gz, asset+".gz")),
			},
			wantGets: []string{"SHA256SUMS", asset + ".gz"},
			wantErr:  "SHA256SUMS has no line for " + asset + ";",
		},
		{
			name: "bad checksum of the plain binary refuses",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(wrong + "  " + asset + "\n"),
			},
			wantGets: []string{"SHA256SUMS", asset},
			wantErr:  "checksum mismatch for " + asset,
		},
		{
			name: "release without a line for this platform refuses",
			files: map[string][]byte{
				asset:        raw,
				"SHA256SUMS": []byte(otherPlatform),
			},
			wantGets: []string{"SHA256SUMS", asset},
			wantErr:  "SHA256SUMS has no line for " + asset + ";",
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			fixture := t.TempDir()
			for name, b := range c.files {
				if err := os.WriteFile(filepath.Join(fixture, name), b, 0o644); err != nil {
					t.Fatal(err)
				}
			}
			home := t.TempDir()
			dest := filepath.Join(home, "bin")
			log := filepath.Join(t.TempDir(), "gets.log")
			tmp := t.TempDir()

			shell := sh
			if c.shell != "" {
				if shell, err = exec.LookPath(c.shell); err != nil {
					t.Skipf("%s isn't installed", c.shell)
				}
			}
			cmd := exec.Command(shell, script)
			cmd.Env = []string{
				"PATH=" + installToolDir(t, c.tools),
				"HOME=" + home,
				"TMPDIR=" + tmp,
				"COSTHOUND_VERSION=" + installTag,
				"COSTHOUND_INSTALL_DIR=" + dest,
				"FIXTURE_DIR=" + fixture,
				"FIXTURE_LOG=" + log,
			}
			var stdout, stderr bytes.Buffer
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			runErr := cmd.Run()

			var gets []string
			logged, _ := os.ReadFile(log)
			for _, u := range strings.Fields(string(logged)) {
				prefix := "https://github.com/ThePun1sh3R/costhound/releases/download/" + installTag + "/"
				if !strings.HasPrefix(u, prefix) {
					t.Errorf("asked for %s, want a URL under %s", u, prefix)
				}
				gets = append(gets, strings.TrimPrefix(u, prefix))
			}
			if strings.Join(gets, " ") != strings.Join(c.wantGets, " ") {
				t.Errorf("downloads = %v, want %v", gets, c.wantGets)
			}

			installed, readErr := os.ReadFile(filepath.Join(dest, "costhound"))
			if c.wantOK {
				if runErr != nil {
					t.Fatalf("install failed: %v\nstdout: %s\nstderr: %s", runErr, &stdout, &stderr)
				}
				if readErr != nil || !bytes.Equal(installed, raw) {
					t.Errorf("installed binary differs from the release's (read error: %v)", readErr)
				}
				if fi, err := os.Stat(filepath.Join(dest, "costhound")); err != nil || fi.Mode().Perm()&0o111 == 0 {
					t.Errorf("installed binary isn't executable (%v)", err)
				}
				if !strings.Contains(stdout.String(), "costhound "+installTag) {
					t.Errorf("stdout lacks the installed binary's version line:\n%s", &stdout)
				}
			} else {
				if runErr == nil {
					t.Fatalf("install succeeded, want a refusal\nstdout: %s", &stdout)
				}
				if readErr == nil {
					t.Errorf("a binary was installed despite the refusal")
				}
				if !strings.Contains(stderr.String(), c.wantErr) {
					t.Errorf("stderr lacks %q:\n%s", c.wantErr, &stderr)
				}
			}
			if left, _ := os.ReadDir(tmp); len(left) != 0 {
				t.Errorf("the installer left %d entries in its temp folder", len(left))
			}
		})
	}
}
