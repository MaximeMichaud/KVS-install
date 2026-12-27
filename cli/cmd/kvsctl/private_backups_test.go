package main

import (
	"strings"
	"testing"

	"github.com/MaximeMichaud/KVS-install/cli/internal/instance"
)

// The command says what is missing on a stack without the private volume, or
// one kvsctl has no record of, before it asks the engine for anything.
func TestPrivateBackupsNeedsTheVolume(t *testing.T) {
	const volume = "services:\n  php-fpm:\n    volumes:\n      - kvs-backups:/var/lib/kvs-backups\n"
	for name, c := range map[string]struct {
		compose string
		state   *instance.State
		want    string
	}{
		"no volume": {"services: {}\n", &instance.State{Current: "26.11.1"}, "26.11.1 has no private volume for the archives of the backup plugin: 'kvsctl upgrade' to 26.12.0 or newer"},
		"no record": {volume, nil, "run 'kvsctl adopt' first"},
	} {
		t.Run(name, func(t *testing.T) {
			root := newRoot(t, "docker/docker-compose.yml", c.compose)
			if c.state != nil {
				saveState(t, root, c.state)
			}
			useRoot(t, root)
			keepFlags(t)
			cmd := rootCmd()
			cmd.SetArgs([]string{"private-backups", "--check", "--root", root})
			if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("error %v, want %q", err, c.want)
			}
		})
	}
}
