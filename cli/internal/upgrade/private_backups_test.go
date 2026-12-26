package upgrade

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/MaximeMichaud/KVS-install/cli/internal/instance"
)

// initMove is the PHP the init step runs, from the checkout: these tests
// drive the script the release ships, not a model of it.
const initMove = "../../../docker/init/lib/private-backups.php"

const (
	oldStack     = "26.11.1"
	privateStack = "26.12.0"
)

// backupCompose is the compose file of a release with the private volume,
// in the format of the fake.
func backupCompose() string {
	const site = " mount:bind:/var/www/example.com:/var/www/kvs"
	const store = " mount:volume:kvs-backups:/var/lib/kvs-backups"
	return "nginx kvs-nginx" + site + ":ro\n" +
		"php-fpm kvs-php needs:mariadb" + site + store + "\n" +
		"mariadb mariadb:${MARIADB_VERSION:-12.3}\n" +
		"manticore kvs-manticore manticore needs:mariadb\n" +
		"cron kvs-cron" + site + store + "\n" +
		"kvs-init kvs-init setup needs:mariadb" + site + store + "\n" +
		"memcached memcached:1.6 memcached\n"
}

func withVolume(v string) rel {
	return rel{version: v, extra: []string{"cron"}, files: map[string]string{"docker/docker-compose.yml": backupCompose()}}
}

func withoutVolume(v string) rel { return rel{version: v, extra: []string{"cron"}} }

// backupSite is a stack with a site and a volume on disk. The one-off
// containers of the move run the real PHP on them: the helper kvsctl embeds,
// and the script of the init image.
type backupSite struct {
	*stack
	php, site, store string
	// free, when set, is the room the helper reports on both sides.
	free int64
	// broken makes the helper fail in a mode and a service, "access cron".
	broken string
	// during are the services that ran while the archives moved.
	during [][]string
}

func newBackupSite(t *testing.T, installed rel, more ...rel) *backupSite {
	t.Helper()
	php, err := exec.LookPath("php")
	if err != nil {
		t.Skip("PHP is needed to move the archives")
	}
	if err := exec.Command(php, "-n", "-r", `exit(function_exists('fsync') ? 0 : 1);`).Run(); err != nil {
		t.Skip("PHP 8.1 or newer is needed to move the archives")
	}
	real := func(dir string) string {
		dir, err := filepath.EvalSymlinks(dir)
		if err != nil {
			t.Fatal(err)
		}
		return dir
	}
	b := &backupSite{stack: newStack(t, "", installed, more...), php: php, site: real(t.TempDir()), store: real(t.TempDir())}
	b.write(backupPlugin, "<?php")
	if err := os.MkdirAll(filepath.Join(b.site, "admin", "data"), 0o755); err != nil {
		t.Fatal(err)
	}
	b.f.with(func(f *fakeDocker) { f.hook = b.hook })
	return b
}

// hook runs the PHP of the one-off containers.
func (b *backupSite) hook(f *fakeDocker, req cliRequest) (cliResponse, bool) {
	line := strings.Join(req.Args, " ")
	moving := func() {
		b.during = append(b.during, slices.DeleteFunc(f.runningServices(), func(s string) bool { return s == mariadbService || s == "manticore" }))
	}
	switch {
	case strings.Contains(line, "KVSCTL_PRIVATE_BACKUPS"):
		at := slices.Index(req.Args, "-n")
		service, args := req.Args[at-1], slices.Clone(req.Args[at:])
		mode := args[4]
		if mode == "return" {
			moving()
		}
		if b.broken == mode+" "+service {
			return cliResponse{Stderr: "Plugin backups: broken for the test\n", Code: 1}, true
		}
		args[5], args[6] = b.site, b.store
		resp := b.run(args...)
		if mode == "inspect" && b.free != 0 && resp.Code == 0 {
			var found pluginBackups
			if err := json.Unmarshal([]byte(resp.Stdout), &found); err != nil {
				b.t.Error(err)
			}
			found.Site.Free, found.Store.Free = b.free, b.free
			data, _ := json.Marshal(found)
			resp.Stdout = string(data)
		}
		return resp, true
	case strings.Contains(line, backupMove):
		services, _, err := f.loadProject(req.Dir)
		if err != nil || f.find(services[backupMover].image) == nil {
			return cliResponse{Stderr: "the image of kvs-init is not on this machine\n", Code: 1}, true
		}
		moving()
		return b.run("-n", initMove, b.site, b.store), true
	case strings.Contains(line, backupMover):
		b.t.Errorf("kvs-init ran something else than the move: %s", line)
	}
	return cliResponse{}, false
}

func (b *backupSite) run(args ...string) cliResponse {
	var out, errs strings.Builder
	cmd := exec.Command(b.php, args...)
	cmd.Stdout, cmd.Stderr = &out, &errs
	resp := cliResponse{}
	if err := cmd.Run(); err != nil {
		resp.Code = 1
	}
	resp.Stdout, resp.Stderr = out.String(), errs.String()
	return resp
}

func (b *backupSite) runner(set ...func(*Options)) *Runner {
	r := b.stack.runner(set...)
	r.Inst.WebRoot = b.site
	return r
}

func (b *backupSite) write(name, content string) {
	b.t.Helper()
	path := name
	if !filepath.IsAbs(name) {
		path = filepath.Join(b.site, name)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		b.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		b.t.Fatal(err)
	}
}

// configure writes the settings of the plugin, a schedule beside the folder.
func (b *backupSite) configure(folder string) {
	b.t.Helper()
	b.write(backupSettings, fmt.Sprintf(`a:2:{s:13:"backup_folder";s:%d:"%s";s:18:"auto_backup_weekly";i:1;}`, len(folder), folder))
}

// folder is the folder the plugin is set to; the schedule must be intact.
func (b *backupSite) folder() string {
	b.t.Helper()
	data, err := os.ReadFile(filepath.Join(b.site, backupSettings))
	if err != nil {
		b.t.Fatal(err)
	}
	m := folderRe.FindSubmatch(data)
	if m == nil || !strings.Contains(string(data), `s:18:"auto_backup_weekly";i:1;`) {
		b.t.Fatalf("the settings of the plugin are damaged: %s", data)
	}
	return string(m[1])
}

// archivesIn are the files of a folder by name, the access file aside.
func (b *backupSite) archivesIn(dir string) map[string]string {
	b.t.Helper()
	out := map[string]string{}
	entries, err := os.ReadDir(dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		b.t.Fatal(err)
	}
	for _, e := range entries {
		data, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil {
			b.t.Fatal(err)
		}
		if e.Name() != ".htaccess" {
			out[e.Name()] = string(data)
		}
	}
	return out
}

func (b *backupSite) siteDir() string { return filepath.Join(b.site, siteBackups) }

// inSite checks that the plugin and every archive are in the site.
func (b *backupSite) inSite(want map[string]string) {
	b.t.Helper()
	if got := b.archivesIn(b.siteDir()); !maps.Equal(got, want) {
		b.t.Errorf("the site holds %v, want %v", got, want)
	}
	if folder := b.folder(); strings.HasPrefix(folder, b.store) {
		b.t.Errorf("the plugin is set to %s", folder)
	}
}

// inVolume checks that the plugin and every archive are in the volume, with
// nothing left under the web root and no unfinished move.
func (b *backupSite) inVolume(want map[string]string) {
	b.t.Helper()
	folder := b.folder()
	if filepath.Dir(folder) != b.store {
		b.t.Fatalf("the plugin is set to %s, want a folder of %s", folder, b.store)
	}
	if got := b.archivesIn(folder); !maps.Equal(got, want) {
		b.t.Errorf("the volume holds %v, want %v", got, want)
	}
	if got := b.archivesIn(b.siteDir()); len(got) != 0 {
		b.t.Errorf("archives are still under the web root: %v", got)
	}
	if _, err := os.Stat(filepath.Join(b.store, ".pending")); !errors.Is(err, os.ErrNotExist) {
		b.t.Errorf("the move is still recorded as unfinished: %v", err)
	}
}

// up checks that the site runs, and that nothing that serves or writes it
// ran while archives moved.
func (b *backupSite) up() {
	b.t.Helper()
	b.f.with(func(f *fakeDocker) {
		for _, s := range backupStops {
			if !slices.Contains(f.runningServices(), s) {
				b.t.Errorf("%s does not run", s)
			}
		}
	})
	for _, running := range b.during {
		if len(running) != 0 {
			b.t.Errorf("%v ran while the archives moved", running)
		}
	}
}

func (b *backupSite) noDowntime() {
	b.t.Helper()
	if n := b.count("compose stop"); n != 0 {
		b.t.Errorf("the site was stopped %d times", n)
	}
}

// moverPulled checks whether the image of kvs-init is on the machine: only
// an upgrade that announces the move needs it.
func (b *backupSite) moverPulled(want bool) {
	b.t.Helper()
	if got := b.held(privateStack, backupMover); got != want {
		b.t.Errorf("the image of kvs-init is on the machine: %t, want %t", got, want)
	}
}

// moverPlanned checks that the plan counts the image of kvs-init with the
// downloads it announces, or leaves it out.
func (b *backupSite) moverPlanned(plan *Plan, want bool) {
	b.t.Helper()
	got := slices.ContainsFunc(plan.ImagesToPull, func(i PlanImage) bool { return i.Service == backupMover })
	if got != want {
		b.t.Errorf("the plan pulls the image of kvs-init: %t, want %t", got, want)
	}
}

// cutAt leaves what a move killed during a copy leaves: its record, the
// archives already copied, and an unfinished file.
func (b *backupSite) cutAt(copied map[string]string, unfinished string) {
	id := strings.Repeat("0123456789abcdef", 2)
	b.write(filepath.Join(b.store, ".pending"), id)
	for name, content := range copied {
		b.write(filepath.Join(b.store, id, name), content)
	}
	b.write(filepath.Join(b.store, id, ".copy-"+strings.Repeat("0a", 12)), unfinished)
}

// noticed checks that the operator was told, once, a line with every text.
func (b *backupSite) noticed(texts ...string) {
	b.t.Helper()
	got := b.rep.notices()
	for _, text := range texts {
		if len(got) != 1 || !strings.Contains(got[0], text) {
			b.t.Errorf("the notices are %q, want one with %q", got, text)
		}
	}
}

func twoArchives() map[string]string {
	return map[string]string{"week 1.tar.gz": "first archive", "42": "second archive"}
}

// seeded is a site on the version before the volume, with archives in the
// default folder of the plugin.
func seeded(t *testing.T, more ...rel) (*backupSite, map[string]string) {
	t.Helper()
	b := newBackupSite(t, withoutVolume(oldStack), more...)
	b.configure("/PATH/admin/data/backup")
	want := twoArchives()
	for name, content := range want {
		b.write(filepath.Join(siteBackups, name), content)
	}
	b.write(filepath.Join(siteBackups, ".htaccess"), "Deny from all")
	return b, want
}

// upgraded is seeded once the upgrade moved the archives.
func upgraded(t *testing.T, more ...rel) (*backupSite, map[string]string) {
	t.Helper()
	b, want := seeded(t, append([]rel{withVolume(privateStack)}, more...)...)
	if err := b.upgrade(b.runner(func(o *Options) { o.Version = privateStack })); err != nil {
		t.Fatal(err)
	}
	b.inVolume(want)
	b.fresh()
	b.during = nil
	return b, want
}

func TestUpgradeMovesThePluginBackups(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	r := b.runner()
	_, plan := b.plan(r)
	if move := plan.BackupsMove(); !strings.Contains(move, "2 archives") || !strings.Contains(move, "the site is down while they are copied") {
		t.Errorf("the plan announces %q", move)
	}
	b.moverPlanned(plan, true)
	if err := b.upgrade(r); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inVolume(want)
	b.up()
	b.moverPulled(true)
	if len(b.during) != 1 {
		t.Errorf("the archives moved %d times, want once", len(b.during))
	}
	if notices := b.rep.notices(); len(notices) != 0 {
		t.Errorf("a move that went well said %q", notices)
	}
	verified := slices.IndexFunc(b.rep.events, isStep(KindStepDone, StepVerify))
	began := slices.IndexFunc(b.rep.events, isStep(KindStepStart, StepBackups))
	if verified < 0 || began < verified {
		t.Errorf("the move began at event %d, the version was verified at %d", began, verified)
	}
	if _, err := os.Stat(filepath.Join(b.siteDir(), ".htaccess")); err != nil {
		t.Errorf("the access file of the default folder is gone: %v", err)
	}
	// Going on to a later release finds them in place, with no downtime.
	stops := b.count("compose stop")
	b.addRelease(withVolume("26.12.1"))
	b.writeManifest()
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back("26.12.1")
	b.inVolume(want)
	if n := b.count("compose stop"); n != stops {
		t.Errorf("the next upgrade stopped the site for archives already in place")
	}
}

func TestUpgradeMovesAPluginThatWasNeverSet(t *testing.T) {
	b := newBackupSite(t, withoutVolume(oldStack), withVolume(privateStack))
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.up()
	data, err := os.ReadFile(filepath.Join(b.site, backupSettings))
	if err != nil {
		t.Fatal(err)
	}
	if m := folderRe.FindSubmatch(data); m == nil || filepath.Dir(string(m[1])) != b.store {
		t.Errorf("the plugin is set to %s", data)
	}
}

func TestUpgradeLeavesOtherBackupFoldersAlone(t *testing.T) {
	for name, set := range map[string]func(b *backupSite){
		"custom folder": func(b *backupSite) { b.configure("/srv/operator/backups") },
		"root folder":   func(b *backupSite) { b.configure("/") },
		"no plugin": func(b *backupSite) {
			b.configure("")
			if err := os.Remove(filepath.Join(b.site, backupPlugin)); err != nil {
				b.t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			b, want := seeded(t, withVolume(privateStack))
			set(b)
			before := b.folder()
			r := b.runner()
			if _, plan := b.plan(r); plan.BackupsMove() != "" {
				t.Errorf("the plan announces %q", plan.BackupsMove())
			}
			if err := b.upgrade(r); err != nil {
				t.Fatal(err)
			}
			b.back(privateStack)
			b.inSite(want)
			b.noDowntime()
			b.moverPulled(false)
			if got := b.folder(); got != before {
				t.Errorf("the plugin was set to %s, and is now set to %s", before, got)
			}
			if notices := b.rep.notices(); len(notices) != 0 {
				t.Errorf("the operator was told %q", notices)
			}
		})
	}
}

// A release without the volume must behave as it always did: this kvsctl
// installs those too.
func TestUpgradeToAReleaseWithoutTheVolume(t *testing.T) {
	b, want := seeded(t, withoutVolume("26.11.2"))
	r := b.runner()
	if _, plan := b.plan(r); plan.BackupsMove() != "" {
		t.Errorf("the plan announces %q", plan.BackupsMove())
	}
	if err := b.upgrade(r); err != nil {
		t.Fatal(err)
	}
	if err := b.rollback(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(oldStack)
	b.inSite(want)
	for _, c := range b.f.commands() {
		if strings.Contains(c, "KVSCTL_PRIVATE_BACKUPS") || strings.Contains(c, "--profile setup") {
			t.Errorf("a version without the volume ran %.80s", c)
		}
	}
}

func TestFailedUpgradeNeverTouchesTheBackups(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	b.f.behave(b.images[privateStack]["php-fpm@8.1"].Ref, behavior{unhealthy: true})
	if err := b.upgrade(b.runner(quick)); !errors.Is(err, ErrRolledBack) {
		t.Fatalf("the upgrade ended with %v", err)
	}
	b.back(oldStack)
	b.inSite(want)
	if got := b.archivesIn(b.store); len(got) != 0 || len(b.during) != 0 {
		t.Errorf("the archives moved during an upgrade that failed: %v", got)
	}
}

// What the move cannot vouch for is found while the site still runs: the
// upgrade stands, the archives stay where they are, and the operator is told.
func TestMoveRefusedWithoutDowntime(t *testing.T) {
	for name, tc := range map[string]struct {
		override string
		free     int64
		damage   func(b *backupSite)
		want     string
		// blocked is set when the plan already tells the operator.
		blocked bool
	}{
		"another volume in cron": {override: "cron - mount:volume:other:/var/lib/kvs-backups", want: "something else at /var/lib/kvs-backups in cron"},
		"another site in cron":   {override: "cron - mount:bind:/srv/www:/var/www/kvs", want: "something else at /var/www/kvs in cron"},
		"read only in php-fpm":   {override: "php-fpm - mount:volume:kvs-backups:/var/lib/kvs-backups:ro", want: "read only in php-fpm"},
		"memory only":            {override: "kvs-init - mount:tmpfs::/var/lib/kvs-backups", want: "no lasting volume at /var/lib/kvs-backups"},
		"inside the site": {
			override: "kvs-init - mount:bind:/var/www/example.com/private:/var/lib/kvs-backups\nphp-fpm - mount:bind:/var/www/example.com/private:/var/lib/kvs-backups\ncron - mount:bind:/var/www/example.com/private:/var/lib/kvs-backups",
			want:     "inside the site",
		},
		"too little space": {free: gib, want: "free some space"},
		"a link among the archives": {
			damage: func(b *backupSite) {
				if err := os.Symlink("week 1.tar.gz", filepath.Join(b.siteDir(), "link")); err != nil {
					b.t.Fatal(err)
				}
			},
			want:    "admin/data/backup holds a folder or a link",
			blocked: true,
		},
		"a folder among the archives": {
			damage: func(b *backupSite) {
				if err := os.Mkdir(filepath.Join(b.siteDir(), "by hand"), 0o755); err != nil {
					b.t.Fatal(err)
				}
			},
			want:    "admin/data/backup holds a folder or a link",
			blocked: true,
		},
		"settings of another kind": {damage: func(b *backupSite) { b.write(backupSettings, "not serialized") }, want: "check the permissions, the free space and the settings"},
	} {
		t.Run(name, func(t *testing.T) {
			b, want := seeded(t, withVolume(privateStack))
			b.free = tc.free
			if tc.override != "" {
				b.write(filepath.Join(b.root, "docker", OverrideFile), tc.override+"\n")
				// The override of the operator comes last here: what counts
				// is what compose makes of all the files.
				b.setEnv(composeFileKey, "docker-compose.yml:"+ReleaseOverride+":"+OverrideFile)
			}
			settings := filepath.Join(b.site, backupSettings)
			if tc.damage != nil {
				tc.damage(b)
			}
			before, err := os.ReadFile(settings)
			if err != nil {
				t.Fatal(err)
			}
			r := b.runner()
			_, plan := b.plan(r)
			if told := strings.Contains(plan.BackupsMove(), "will not move"); told != tc.blocked {
				t.Errorf("the plan announces %q", plan.BackupsMove())
			}
			b.moverPlanned(plan, !tc.blocked)
			if err := b.upgrade(r); err != nil {
				t.Fatal(err)
			}
			b.back(privateStack)
			b.up()
			b.noDowntime()
			b.moverPulled(!tc.blocked)
			b.noticed(tc.want, "none was lost", "kvsctl private-backups")
			after, err := os.ReadFile(settings)
			if err != nil || string(after) != string(before) {
				t.Errorf("the settings of the plugin changed to %s (%v)", after, err)
			}
			for archive, content := range want {
				if got, err := os.ReadFile(filepath.Join(b.siteDir(), archive)); err != nil || string(got) != content {
					t.Errorf("%s holds %q (%v)", archive, got, err)
				}
			}
		})
	}
}

// A copy killed part way took room: the next move keeps the archives it
// copied, removes the unfinished one, and asks room for what is left alone.
func TestMoveNeedsRoomForWhatIsLeft(t *testing.T) {
	for name, short := range map[string]int64{"just enough": 0, "a byte short": 1} {
		t.Run(name, func(t *testing.T) {
			b, want := seeded(t, withVolume(privateStack))
			b.cutAt(map[string]string{"42": want["42"]}, "first")
			b.free = gib + int64(len(want["week 1.tar.gz"])-len("first")) - short
			if err := b.upgrade(b.runner()); err != nil {
				t.Fatal(err)
			}
			b.back(privateStack)
			b.up()
			if short > 0 {
				b.inSite(want)
				b.noticed("free some space")
				return
			}
			b.inVolume(want)
		})
	}
}

// The same on the way back, for a rollback killed while it copied.
func TestRollbackNeedsRoomForWhatIsLeft(t *testing.T) {
	b, want := upgraded(t)
	b.write(filepath.Join(b.store, ".pending"), filepath.Base(b.folder()))
	b.write(filepath.Join(siteBackups, "42"), want["42"])
	b.write(filepath.Join(siteBackups, ".return-"+strings.Repeat("0a", 12)), "first")
	left := gib + int64(len(want["week 1.tar.gz"])-len("first"))
	b.free = left - 1
	if err := b.rollback(b.runner()); err == nil || !strings.Contains(err.Error(), "free some space") {
		t.Fatalf("a rollback without room ended with %v", err)
	}
	b.back(privateStack)
	if len(b.during) != 0 {
		t.Error("the archives moved without room for them")
	}
	b.free = left
	b.fresh()
	if err := b.rollback(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(oldStack)
	b.inSite(want)
	b.up()
}

// conflict leaves an unfinished move whose folder holds another archive
// under the name of one of the site: the init step stops on it.
func (b *backupSite) conflict() (clear func()) {
	id := strings.Repeat("0123456789abcdef", 2)
	b.write(filepath.Join(b.store, ".pending"), id)
	other := filepath.Join(b.store, id, "week 1.tar.gz")
	b.write(other, "another archive")
	return func() {
		if err := os.Remove(other); err != nil {
			b.t.Fatal(err)
		}
	}
}

func TestMoveThatStopsBringsTheSiteBack(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	clear := b.conflict()
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatalf("a move that stopped failed the upgrade: %v", err)
	}
	b.back(privateStack)
	b.inSite(want)
	b.up()
	b.noticed("A private backup differs from the original", "kvsctl private-backups")

	// The command says where things are, then finishes the move.
	r := b.runner()
	if where, err := r.CheckBackups(context.Background(), b.state()); err == nil || !strings.Contains(err.Error(), "did not end") {
		t.Errorf("the check says %q, %v", where, err)
	}
	clear()
	b.fresh()
	if err := b.runner().PrivateBackups(context.Background(), b.state()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inVolume(want)
	b.up()
	if where, err := r.CheckBackups(context.Background(), b.state()); err != nil || !strings.Contains(where, "2 archives") {
		t.Errorf("the check says %q, %v", where, err)
	}
}

// PHP and cron must both reach the folder the plugin is left on.
func TestMoveBacksOutOfAFolderCronCannotUse(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	b.broken = "access cron"
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inSite(want)
	b.up()
	b.noticed("cron cannot use", "the archives are back in admin/data/backup")
}

func TestRecoverStartsTheSiteTheMoveLeftDown(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	starts := 0
	b.f.with(func(f *fakeDocker) {
		f.hook = func(f *fakeDocker, req cliRequest) (cliResponse, bool) {
			if len(req.Args) > 1 && req.Args[1] == "start" {
				if starts++; starts == 1 {
					return cliResponse{Stderr: "the engine is out of order\n", Code: 1}, true
				}
			}
			return b.hook(f, req)
		}
	})
	err := b.upgrade(b.runner())
	if !errors.Is(err, ErrNotRecorded) || !strings.Contains(err.Error(), "kvsctl recover") || !strings.Contains(err.Error(), "the engine is out of order") {
		t.Fatalf("the upgrade ended with %v", err)
	}
	j := b.journal()
	if j == nil || j.Phase != instance.PhaseRecord || len(j.Stopped) != 3 {
		t.Fatalf("the journal is %+v", j)
	}
	b.fresh()
	if err := b.recover(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inVolume(want)
	b.up()
}

func TestRecoverFinishesACutMove(t *testing.T) {
	for name, cut := range map[string]func(Event) bool{
		"before the look":       isStep(KindStepStart, StepBackups),
		"before the stop":       isLog("stopping nginx, php-fpm, cron"),
		"with the site stopped": isLog("starting nginx, php-fpm, cron again"),
		"once the site is back": isStep(KindStepDone, StepBackups),
	} {
		t.Run(name, func(t *testing.T) {
			b, want := seeded(t, withVolume(privateStack))
			b.cutUpgrade(b.runner(), cut)
			if j := b.journal(); j == nil || j.Phase != instance.PhaseRecord {
				t.Fatalf("the journal is %+v", j)
			}
			b.fresh()
			if err := b.recover(b.runner()); err != nil {
				t.Fatal(err)
			}
			b.back(privateStack)
			b.inVolume(want)
			b.up()
		})
	}
}

// cutUpgrade shadows the one of the stack, which would plan with a runner of
// its own web root.
func (b *backupSite) cutUpgrade(r *Runner, cut func(Event) bool) { b.stack.cutUpgrade(r, cut) }

func TestRollbackBringsTheBackupsBack(t *testing.T) {
	b, want := upgraded(t)
	b.write(filepath.Join(b.folder(), "week 2.tar.gz"), "made since")
	want["week 2.tar.gz"] = "made since"
	private := b.folder()
	// Left by a move that was killed in the middle of a copy.
	b.write(filepath.Join(private, ".copy-0123456789abcdef01234567"), "arch")
	b.fresh()
	if err := b.rollback(b.runner(func(o *Options) { o.Yes = false })); err != nil {
		t.Fatal(err)
	}
	b.back(oldStack)
	b.inSite(want)
	b.up()
	if len(b.rep.questions) != 1 || !strings.Contains(b.rep.questions[0], "3 archives") || !strings.Contains(b.rep.questions[0], "the site is down while they are copied") {
		t.Errorf("the rollback asked %q", b.rep.questions)
	}
	if _, err := os.Stat(private); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the private folder is still there: %v", err)
	}
	if notices := b.rep.notices(); len(notices) != 0 {
		t.Errorf("a rollback that went well said %q", notices)
	}
	// And forward again.
	b.fresh()
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inVolume(want)
	b.up()
}

func TestRollbackKeepsUncopiedFilesInTheVolume(t *testing.T) {
	b, want := upgraded(t)
	kept := filepath.Join(b.folder(), ".htaccess")
	b.write(kept, "private settings")
	if err := b.rollback(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.inSite(want)
	if data, err := os.ReadFile(kept); err != nil || string(data) != "private settings" {
		t.Errorf("uncopied file in volume: %q, %v", data, err)
	}
	b.up()
}

func TestRollbackBetweenVersionsWithTheVolume(t *testing.T) {
	b, want := upgraded(t, withVolume("26.12.1"))
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back("26.12.1")
	if err := b.rollback(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inVolume(want)
	if len(b.during) != 0 {
		t.Error("the archives moved between two versions that both mount the volume")
	}
}

func TestRollbackRefusedWhenTheBackupsCannotComeBack(t *testing.T) {
	for name, tc := range map[string]struct {
		set  func(b *backupSite)
		want string
		// stops is set for what only the return itself can find.
		stops bool
	}{
		"another archive of that name": {
			set:   func(b *backupSite) { b.write(filepath.Join(siteBackups, "week 1.tar.gz"), "another archive") },
			want:  "has the name of a private one and another content",
			stops: true,
		},
		"too little space": {set: func(b *backupSite) { b.free = gib }, want: "free some space"},
		"a volume that is gone": {
			set: func(b *backupSite) {
				if err := os.Rename(b.folder(), filepath.Join(b.store, "elsewhere")); err != nil {
					b.t.Fatal(err)
				}
			},
			want: "restore the kvs-backups volume",
		},
		"a PHP that does not run": {
			set: func(b *backupSite) {
				b.broken = "inspect php-fpm"
				b.configure(backupStore + "/0123456789abcdef0123456789abcdef")
			},
			want: "broken for the test",
		},
	} {
		t.Run(name, func(t *testing.T) {
			b, _ := upgraded(t)
			tc.set(b)
			before := b.folder()
			stops := b.count("compose stop")
			err := b.rollback(b.runner())
			if err == nil || !strings.Contains(err.Error(), tc.want) || !strings.Contains(err.Error(), "the stack is still on "+privateStack) {
				t.Fatalf("the rollback ended with %v", err)
			}
			b.back(privateStack)
			b.up()
			if got := b.folder(); got != before {
				t.Errorf("the plugin was set to %s, and is now set to %s", before, got)
			}
			if stopped := b.count("compose stop") != stops; stopped != tc.stops {
				t.Errorf("the site was stopped: %v, want %v", stopped, tc.stops)
			}
			if tc.stops {
				if _, err := os.Stat(filepath.Join(b.store, ".pending")); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("a return that changed nothing left its record: %v", err)
				}
			}
		})
	}
}

// A rollback is the repair of a stack whose PHP does not run: archives that
// never moved must not hold it back.
func TestRollbackOfABrokenPHPWithNothingToBringBack(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	b.broken = "inspect php-fpm"
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.noticed("broken for the test")
	if err := b.rollback(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(oldStack)
	b.inSite(want)
}

func TestRecoverOfAFailedRollbackSaysWhereTheBackupsAre(t *testing.T) {
	b, want := upgraded(t)
	b.f.behave(b.images[oldStack]["php-fpm@8.1"].Ref, behavior{unhealthy: true})
	if err := b.rollback(b.runner(quick)); !errors.Is(err, ErrRollbackFailed) {
		t.Fatalf("the rollback ended with %v", err)
	}
	b.inSite(want)
	b.fresh()
	if err := b.recover(b.runner()); err != nil {
		t.Fatal(err)
	}
	b.back(privateStack)
	b.inSite(want)
	b.noticed("under the web root", "kvsctl private-backups")
	b.fresh()
	if err := b.runner().PrivateBackups(context.Background(), b.state()); err != nil {
		t.Fatal(err)
	}
	b.inVolume(want)
	b.up()
}

// A return killed part way leaves the record of the init step, which then
// brings the archives into the volume whichever side the plugin is on.
func TestInitStepFinishesACutReturn(t *testing.T) {
	for name, switched := range map[string]bool{"before the switch": false, "after the switch": true} {
		t.Run(name, func(t *testing.T) {
			b, want := upgraded(t)
			private := b.folder()
			b.write(filepath.Join(b.store, ".pending"), filepath.Base(private))
			b.write(filepath.Join(siteBackups, "week 1.tar.gz"), want["week 1.tar.gz"])
			b.write(filepath.Join(siteBackups, ".return-"+strings.Repeat("0a", 12)), "second")
			if switched {
				b.write(filepath.Join(siteBackups, "42"), want["42"])
				b.configure(b.siteDir())
				if err := os.Remove(filepath.Join(private, "42")); err != nil {
					t.Fatal(err)
				}
			}
			if err := b.runner().PrivateBackups(context.Background(), b.state()); err != nil {
				t.Fatal(err)
			}
			b.inVolume(want)
			if b.folder() != private {
				t.Errorf("the archives moved to %s, want %s again", b.folder(), private)
			}
			b.up()
		})
	}
}

func TestPrivateBackupsAsksAndRefuses(t *testing.T) {
	b, want := seeded(t, withVolume(privateStack))
	ctx := context.Background()
	if err := b.runner().PrivateBackups(ctx, b.state()); err == nil || !strings.Contains(err.Error(), "has no private volume") {
		t.Errorf("a version without the volume answered %v", err)
	}
	if _, err := b.runner().CheckBackups(ctx, nil); err == nil || !strings.Contains(err.Error(), "kvsctl adopt") {
		t.Errorf("a stack kvsctl does not know answered %v", err)
	}
	b.free = 1
	if err := b.upgrade(b.runner()); err != nil {
		t.Fatal(err)
	}
	ask := func(o *Options) { o.Yes = false }
	b.fresh().answer = false
	if err := b.runner(ask).PrivateBackups(ctx, b.state()); err == nil || !strings.Contains(err.Error(), "nothing was changed") {
		t.Errorf("a no answered %v", err)
	}
	if len(b.rep.questions) != 1 || !strings.Contains(b.rep.questions[0], "2 archives") {
		t.Errorf("the command asked %q", b.rep.questions)
	}
	b.fresh()
	err := b.runner(ask).PrivateBackups(ctx, b.state())
	if err == nil || !strings.Contains(err.Error(), "free some space") || !strings.Contains(err.Error(), "the site is up") {
		t.Errorf("a move without room answered %v", err)
	}
	if _, err := b.runner().CheckBackups(ctx, b.state()); err == nil || !strings.Contains(err.Error(), "under the web root") {
		t.Errorf("the check answered %v", err)
	}
	// An image the release does not pin, of a checkout built on the machine
	// for instance, is not trusted with the archives.
	b.free = 0
	state := b.state()
	state.ReleaseImages = nil
	if err := b.runner().PrivateBackups(ctx, state); err == nil || !strings.Contains(err.Error(), "is not the image 26.12.0 pins") {
		t.Errorf("a stack without its pins answered %v", err)
	}
	b.noDowntime()
	b.back(privateStack)
	b.inSite(want)
	b.up()
}

// The compose file the stack ships has the volume where kvsctl looks for it,
// and the real docker compose prints its mounts the way backupMounts reads
// them, those of an override included. The part that needs the compose plugin
// is gated like the parity tests of dockerx.
func TestBackupMountsOfTheShippedStack(t *testing.T) {
	shipped, err := os.ReadFile("../../../docker/docker-compose.yml")
	if err != nil {
		t.Fatal(err)
	}
	if !mountsBackups(shipped) {
		t.Fatal("docker/docker-compose.yml does not mount the private volume")
	}
	if mountsBackups([]byte("services:\n  # was: kvs-backups:/var/lib/kvs-backups\n  cron: {}\n")) {
		t.Error("a comment passes for a mount")
	}
	if os.Getenv("KVSCTL_COMPOSE_PARITY") != "1" {
		t.Skip("set KVSCTL_COMPOSE_PARITY=1 to compare with docker compose")
	}
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker is not installed")
	}
	env := "DOMAIN=example.com\n"
	for _, key := range requiredVariables(shipped) {
		if key != "DOMAIN" {
			env += key + "=1\n"
		}
	}
	inst := testInstance(t, env)
	write := func(name, content string) {
		if err := os.WriteFile(filepath.Join(inst.DockerDir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("docker-compose.yml", string(shipped))
	r := &Runner{Inst: inst, Reporter: &recorder{}}
	pin := "example.com/kvs/init:1@" + digestOf("init")
	write(OverrideFile, "services:\n  kvs-init:\n    build: !reset null\n    image: "+pin+"\n")
	if image, err := r.backupMounts(context.Background()); err != nil || !samePin(image, pin) {
		t.Errorf("the shipped stack: %q, %v", image, err)
	}
	for override, want := range map[string]string{
		"services:\n  cron:\n    volumes:\n      - other:/var/lib/kvs-backups\nvolumes:\n  other:\n":                              "something else at /var/lib/kvs-backups in cron",
		"services:\n  php-fpm:\n    volumes:\n      - kvs-backups:/var/lib/kvs-backups:ro\n":                                      "read only in php-fpm",
		"services:\n  cron:\n    volumes: !override\n      - /var/www/example.com:/var/www/kvs\n":                                 "no lasting volume at /var/lib/kvs-backups",
		"services:\n  cron:\n    volumes: !override\n      - /srv/other:/var/www/kvs\n      - kvs-backups:/var/lib/kvs-backups\n": "something else at /var/www/kvs in cron",
	} {
		write(OverrideFile, override)
		if _, err := r.backupMounts(context.Background()); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("override %q: %v, want %q", override, err, want)
		}
	}
}

// A custom directory stays where the operator put it. A successful check
// still requires that neither service resolves that path inside the site.
func TestPrivateBackupsCheckCustomFolder(t *testing.T) {
	b, _ := upgraded(t)
	stopped := b.count("compose stop")
	external := t.TempDir()
	alias := filepath.Join(external, "points-at-site")
	if err := os.Symlink(b.site, alias); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{b.site, filepath.Join(b.site, "admin"), alias, external} {
		b.configure(path)
		_, err := b.runner().CheckBackups(context.Background(), b.state())
		if path == external {
			if err != nil {
				t.Errorf("outside folder: %v", err)
			}
		} else if err == nil || !strings.Contains(err.Error(), "web root") {
			t.Errorf("checking %q returned %v", path, err)
		}
		if b.folder() != path {
			t.Fatal("check rewrote a custom setting")
		}
	}
	if b.count("compose stop") != stopped {
		t.Fatal("the check stopped a service")
	}
}
