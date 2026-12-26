package upgrade

import (
	"cmp"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/MaximeMichaud/KVS-install/cli/internal/dockerx"
	"github.com/MaximeMichaud/KVS-install/cli/internal/instance"
	"github.com/MaximeMichaud/KVS-install/cli/internal/release"
)

// From 26.12.0 on, the stack keeps the archives of the KVS backup plugin,
// database dumps and site configuration together, in a volume of their own
// that Nginx does not mount. A new installation starts that way. An existing
// one still has its archives in admin/data/backup, under the web root, and
// an upgrade never runs kvs-init: it calls the one step of that image that
// moves them, once the new version passed its verification.
//
// That order is what keeps the archives safe. An upgrade that fails is
// rolled back before the move, so the archives never moved. A move that
// fails leaves the plugin on a folder the new version reaches, the default
// one or the volume, so the upgrade stands and the move is tried again on its
// own. Only a manual rollback to a version without the volume has something
// to undo, and it brings the archives back before it lays any file.
const (
	// backupStore is where php-fpm, cron and kvs-init mount the volume, and
	// siteMount where they mount the site.
	backupStore = "/var/lib/kvs-backups"
	siteMount   = "/var/www/kvs"
	// backupMover is the service whose image ships the move, and backupMove
	// the script of that image that runs it and nothing else of the setup.
	backupMover = "kvs-init"
	backupMove  = "/init/docker-entrypoint.d/65-private-backups.sh"
	// siteBackups and backupSettings are the default folder of the plugin
	// and its settings, under the web root.
	siteBackups    = "admin/data/backup"
	backupSettings = "admin/data/plugins/backup/data.dat"
	backupPlugin   = "admin/plugins/backup/backup.php"
	// backupRoom is what a copy of the archives leaves free: MariaDB may
	// write to the same filesystem.
	backupRoom = gib
)

var (
	// backupUsers are the services that read and write the archives.
	backupUsers = []string{"php-fpm", "cron"}
	// backupStops are the services that stop while the archives move:
	// nothing may write an archive or the settings of the plugin meanwhile.
	backupStops = []string{"nginx", "php-fpm", "cron"}
)

// The helper is part of kvsctl for the same reason as cacheConfigPHP. It
// looks before anything stops, and brings the archives back for a rollback.
//
//go:embed private_backups.php
var privateBackupsPHP string

// pluginBackups is what the helper finds: where the plugin keeps its
// archives, and what the site and the volume hold.
type pluginBackups struct {
	Plugin bool `json:"plugin"`
	// Place is "default", "private" or "custom", for a folder the operator
	// chose, which kvsctl never touches.
	Place  string `json:"place"`
	Folder string `json:"folder"`
	// Missing is set when the plugin names a folder the volume lacks, and
	// Pending when a move or a return did not end.
	Missing bool        `json:"missing"`
	Pending bool        `json:"pending"`
	Site    backupUsage `json:"site"`
	Store   backupUsage `json:"store"`
}

type backupUsage struct {
	Files int   `json:"files"`
	Bytes int64 `json:"bytes"`
	Free  int64 `json:"free"`
	// Held is what a copy to this side that was cut short left here: the
	// next one keeps it or removes it first, so it needs no new room.
	Held int64 `json:"held"`
}

func (u backupUsage) String() string {
	if u.Files == 1 {
		return fmt.Sprintf("1 archive (%s)", humanBytes(u.Bytes))
	}
	return fmt.Sprintf("%d archives (%s)", u.Files, humanBytes(u.Bytes))
}

// mountsBackups reports whether a docker-compose.yml of the stack mounts the
// private volume: what tells a version that has it from an older one.
func mountsBackups(compose []byte) bool {
	for _, line := range strings.Split(string(compose), "\n") {
		if line = strings.TrimSpace(line); !strings.HasPrefix(line, "#") && strings.Contains(line, backupStore) {
			return true
		}
	}
	return false
}

// keepsBackups is mountsBackups for the compose file of a docker directory,
// false when it cannot be read.
func keepsBackups(dockerDir string) bool {
	data, err := os.ReadFile(filepath.Join(dockerDir, "docker-compose.yml"))
	return err == nil && mountsBackups(data)
}

// backupHelper runs one mode of the helper in a one-off container of a
// service, as the owner of the site and without the php.ini of the stack.
func (r *Runner) backupHelper(ctx context.Context, service, mode string, args ...string) (string, error) {
	return dockerx.ComposeOutput(ctx, r.Inst.DockerDir, append([]string{
		"run", "--rm", "-T", "--no-deps", "--user", "1000:1000", "--entrypoint", "php", service,
		"-n", "-r", strings.TrimPrefix(privateBackupsPHP, "<?php\n"), "--", mode, siteMount, backupStore,
	}, args...)...)
}

// lookBound bounds the calls that only look: a copy has no bound, since an
// archive can take a long time.
const lookBound = 2 * time.Minute

func (r *Runner) inspectBackups(ctx context.Context) (*pluginBackups, error) {
	ctx, cancel := context.WithTimeout(ctx, lookBound)
	defer cancel()
	out, err := r.backupHelper(ctx, "php-fpm", "inspect")
	if err != nil {
		return nil, fmt.Errorf("the folder of the backup plugin could not be examined: %s", backupReason(err))
	}
	var found pluginBackups
	if err := json.Unmarshal([]byte(out), &found); err != nil {
		return nil, fmt.Errorf("the folder of the backup plugin could not be examined: %w", err)
	}
	return &found, nil
}

// backupAccess checks that PHP and cron both read and write a folder.
func (r *Runner) backupAccess(ctx context.Context, folder string) error {
	for _, service := range backupUsers {
		bounded, cancel := context.WithTimeout(ctx, lookBound)
		_, err := r.backupHelper(bounded, service, "access", folder)
		cancel()
		if err != nil {
			return fmt.Errorf("%s cannot use %s: %s", service, folder, backupReason(err))
		}
	}
	return nil
}

// backupReason is what the helper or the init step said, without the
// command that ran it.
func backupReason(err error) string {
	text := err.Error()
	for _, mark := range []string{"Plugin backups: ", "Backup migration stopped. "} {
		if i := strings.LastIndex(text, mark); i >= 0 {
			return strings.TrimSuffix(strings.TrimSpace(firstLine(text[i+len(mark):])), ".")
		}
	}
	return errLine(err)
}

// settleBackups moves the archives of the backup plugin to the private
// volume at the end of a run whose version passed its verification. A move
// that cannot be made is told in a notice and leaves the run a success: the
// plugin still uses a folder the version reaches. The error is a site that
// did not come back after the services stopped for the move: the journal
// stays, and recover starts them again.
func (r *Runner) settleBackups(ctx context.Context, state *instance.State, j *instance.Journal) error {
	if j.Action == instance.ActionRollback || (!keepsBackups(r.Inst.DockerDir) && len(j.Stopped) == 0) {
		return nil
	}
	const again = "run 'kvsctl private-backups' to move them"
	if ctx.Err() != nil && len(j.Stopped) == 0 {
		r.notice("interrupted before the archives of the backup plugin were moved to the private volume; " + again)
		return nil
	}
	kept, down := r.moveBackups(ctx, j)
	if kept != nil {
		r.notice(fmt.Sprintf("the archives of the backup plugin were not all moved to the private volume: %s; none was lost and the plugin still reaches its folder; once that is fixed, %s", errLine(kept), again))
	}
	return r.backupsDown(state, j, down)
}

// backupsDown is the error of a run whose services did not come back after
// the archives moved, nil for no error.
func (r *Runner) backupsDown(state *instance.State, j *instance.Journal, down error) error {
	if down == nil {
		return nil
	}
	r.noteFailure(j, down)
	return &failure{
		msg:   fmt.Sprintf("%s is installed, but the site did not come back after the services stopped to move the archives of the backup plugin: %s; once the cause is fixed, run 'kvsctl recover'%s", state.Label(j.To), errLine(down), r.logNote()),
		cause: down,
		kind:  ErrNotRecorded,
	}
}

// moveBackups moves the archives, then starts what it stopped, whatever
// became of the move. kept is why the archives are not all in the volume,
// down why the site is not back. Once it began it runs to its end: an
// interrupt would only leave the site down.
func (r *Runner) moveBackups(ctx context.Context, j *instance.Journal) (kept, down error) {
	ctx = context.WithoutCancel(ctx)
	r.start(StepBackups, "archives of the KVS backup plugin")
	done, kept := r.moveArchives(ctx, j)
	down = r.resumeSite(ctx, j)
	switch {
	case down != nil:
		r.fail(StepBackups, errLine(down))
	case kept != nil:
		r.fail(StepBackups, errLine(kept))
	default:
		r.done(StepBackups, done)
	}
	return kept, down
}

// moveArchives is the move itself. Everything it needs is checked while the
// site still runs, so a stack that cannot take the move has no downtime.
func (r *Runner) moveArchives(ctx context.Context, j *instance.Journal) (done string, err error) {
	found, err := r.inspectBackups(ctx)
	if err != nil {
		return "", err
	}
	switch {
	case !found.Plugin:
		return "the site has no backup plugin", nil
	case found.Place == "custom":
		r.log("the backup plugin uses a folder of your choice, " + found.Folder + ", which is left as it is: keep it outside the web root and mounted in both php-fpm and cron ('kvsctl private-backups --check' tries it)")
		return "custom folder, left as it is", nil
	case found.Missing:
		return "", fmt.Errorf("the plugin is set to %s, which the volume does not hold: restore the kvs-backups volume of this site, or choose another folder in the plugin", found.Folder)
	case found.Place == "private" && !found.Pending:
		return "already in the private volume", nil
	}
	image, err := r.backupMounts(ctx)
	if err != nil {
		return "", err
	}
	if !slices.ContainsFunc(j.Pins, func(pin string) bool { return samePin(pin, image) }) {
		return "", fmt.Errorf("compose runs %s for %s, which is not the image %s pins: only that one is known to move the archives", image, backupMover, j.To)
	}
	if err := roomFor(found.Site.Bytes-found.Store.Held, found.Store.Free, "the kvs-backups volume"); err != nil {
		return "", err
	}
	if err := r.ensureImages(ctx, []string{image}); err != nil {
		return "", err
	}
	r.log(fmt.Sprintf("moving %s from %s to the private volume, each one copied, verified, then removed", found.Site, siteBackups))
	if err := r.stopServices(ctx, j, backupStops, "once the archives are moved"); err != nil {
		return "", err
	}
	if _, err := dockerx.ComposeOutput(ctx, r.Inst.DockerDir, "--profile", "setup", "run", "--rm", "-T", "--no-deps", "--entrypoint", backupMove, backupMover); err != nil {
		return "", errors.New(backupReason(err))
	}
	// The step answers 0 for more than a move. What counts is where the
	// plugin is now, and that both services get there.
	after, err := r.inspectBackups(ctx)
	if err != nil {
		return "", err
	}
	if after.Place != "private" || after.Pending || after.Missing {
		return "", fmt.Errorf("the plugin is still set to %q after the move", after.Folder)
	}
	if err := r.backupAccess(ctx, after.Folder); err != nil {
		if _, back := r.backupHelper(ctx, "php-fpm", "return"); back != nil {
			return "", fmt.Errorf("%w, and the archives could not be brought back: %s", err, backupReason(back))
		}
		return "", fmt.Errorf("%w: the archives are back in %s", err, siteBackups)
	}
	return fmt.Sprintf("%s in the private volume", after.Store), nil
}

// resumeSite starts the services the move stopped and waits for the site,
// and does nothing when none was stopped.
func (r *Runner) resumeSite(ctx context.Context, j *instance.Journal) error {
	if len(j.Stopped) == 0 {
		return nil
	}
	if err := r.startWriters(ctx, j.Stopped); err != nil {
		return err
	}
	if err := r.verify(ctx, j.Ignored, r.dbBudget(false)); err != nil {
		return err
	}
	j.Stopped = nil
	if err := r.Inst.SaveJournal(j); err != nil {
		r.log("the journal could not be updated: " + err.Error())
	}
	return nil
}

// roomFor refuses a copy that would not leave backupRoom free.
func roomFor(bytes, free int64, where string) error {
	if bytes <= 0 || free >= bytes+backupRoom {
		return nil
	}
	return fmt.Errorf("%s has %s free, and the copy of the archives takes %s and leaves %s free: free some space, or remove old archives in the plugin", where, humanBytes(free), humanBytes(bytes), humanBytes(backupRoom))
}

// samePin reports whether two references, each at its digest, are the same
// image of the same repository.
func samePin(a, b string) bool {
	_, da, oka := strings.Cut(a, "@")
	_, db, okb := strings.Cut(b, "@")
	return oka && okb && da == db && dockerx.RefName(a) == dockerx.RefName(b)
}

// composeMount is a mount of a service as compose resolves it, the files
// and the overrides of the operator together.
type composeMount struct {
	Type     string `json:"type"`
	Source   string `json:"source"`
	Target   string `json:"target"`
	ReadOnly bool   `json:"read_only"`
	Volume   struct {
		Subpath string `json:"subpath"`
	} `json:"volume"`
}

// backupMounts checks that php-fpm, cron and kvs-init mount one and the same
// site and one and the same volume for the archives, both writable, and
// returns the image of kvs-init. An override that gives one of them another
// mount would have the plugin of one service write where the other does not
// read, or the move fill a folder nobody sees.
func (r *Runner) backupMounts(ctx context.Context) (image string, err error) {
	out, err := dockerx.ComposeOutput(ctx, r.Inst.DockerDir, "--profile", "setup", "config", "--format", "json")
	if err != nil {
		return "", fmt.Errorf("the mounts of the stack could not be read: %w", err)
	}
	var project struct {
		Services map[string]struct {
			Image   string         `json:"image"`
			Volumes []composeMount `json:"volumes"`
		} `json:"services"`
	}
	if err := json.Unmarshal([]byte(out), &project); err != nil {
		return "", fmt.Errorf("the mounts of the stack could not be read: %w", err)
	}
	var shared [2]composeMount
	for i, target := range []string{siteMount, backupStore} {
		for _, service := range append([]string{backupMover}, backupUsers...) {
			mounts := project.Services[service].Volumes
			at := slices.IndexFunc(mounts, func(m composeMount) bool { return path.Clean(m.Target) == target })
			switch {
			case at < 0 || mounts[at].Source == "" || (mounts[at].Type != "volume" && mounts[at].Type != "bind"):
				return "", fmt.Errorf("compose gives %s no lasting volume at %s: check the overrides of this stack", service, target)
			case mounts[at].ReadOnly:
				return "", fmt.Errorf("compose mounts %s read only in %s: check the overrides of this stack", target, service)
			}
			m := mounts[at]
			m.Target = target
			if service == backupMover {
				shared[i] = m
			} else if m != shared[i] {
				return "", fmt.Errorf("compose mounts something else at %s in %s than in %s: check the overrides of this stack", target, service, backupMover)
			}
		}
	}
	site, store := shared[0], shared[1]
	if store.Type == "bind" && site.Type == "bind" && within(store.Source, site.Source) {
		return "", fmt.Errorf("%s is mounted from %s, inside the site: check the overrides of this stack", backupStore, store.Source)
	}
	return project.Services[backupMover].Image, nil
}

// within reports whether a path is dir or below it.
func within(name, dir string) bool {
	rel, err := filepath.Rel(dir, name)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, "../")
}

// backupsToReturn is what a manual rollback has to bring back into the
// site: the archives of a plugin set to the private volume, when the
// version installed mounts it and the previous one does not. That version
// would leave the plugin on a folder PHP cannot reach, its archives out of
// sight. nil means there is nothing to bring back. It changes nothing, and
// its error refuses the rollback.
func (r *Runner) backupsToReturn(ctx context.Context, state *instance.State, prevDir string) (*pluginBackups, error) {
	if !keepsBackups(r.Inst.DockerDir) || keepsBackups(filepath.Join(prevDir, "docker")) {
		return nil, nil
	}
	refuse := func(why string) error {
		return fmt.Errorf("%s does not mount the private volume of the backup plugin, and its archives cannot come back into the site: %s; nothing was changed, the stack is still on %s", state.Label(state.Previous), why, state.Label(state.Current))
	}
	found, err := r.inspectBackups(ctx)
	switch {
	case err != nil:
		// A rollback is the repair of a stack whose PHP may not even run.
		// The settings of the plugin say whether it can do without this.
		if folder, rerr := r.backupFolder(); rerr == nil && !strings.HasPrefix(folder, backupStore) {
			r.log(err.Error() + "; its settings name no private folder, so there is no archive to bring back")
			return nil, nil
		}
		return nil, refuse(err.Error())
	case !found.Plugin || found.Place != "private":
		return nil, nil
	case found.Missing:
		return nil, refuse(fmt.Sprintf("the plugin is set to %s, which the volume does not hold: restore the kvs-backups volume of this site, or choose another folder in the plugin", found.Folder))
	}
	if err := roomFor(found.Store.Bytes-found.Site.Held, found.Site.Free, "the filesystem of the site"); err != nil {
		return nil, refuse(err.Error())
	}
	return found, nil
}

// returnQuestion is what a rollback adds to its question for them.
func (b *pluginBackups) returnQuestion(version string) string {
	return fmt.Sprintf(" %s keeps the archives of the backup plugin under the web root: %s come back from the private volume to %s, and the site is down while they are copied.", version, b.Store, siteBackups)
}

// returnBackups brings the archives back into the site, before a manual
// rollback lays its first file. The journal says it began: whoever undoes
// the rollback is told where the archives are.
func (r *Runner) returnBackups(ctx context.Context, j *instance.Journal, found *pluginBackups) error {
	j.BackupsReturned = true
	if err := r.Inst.SaveJournal(j); err != nil {
		return fmt.Errorf("the journal could not be updated: %w", err)
	}
	if err := r.stopServices(ctx, j, backupStops, "once the rollback is over"); err != nil {
		return err
	}
	r.log(fmt.Sprintf("bringing %s back from the private volume to %s, each one copied, verified, then removed", found.Store, siteBackups))
	if _, err := r.backupHelper(ctx, "php-fpm", "return"); err != nil {
		return errors.New(backupReason(err))
	}
	r.log("the backup plugin uses " + siteBackups + " again")
	return nil
}

// noteReturned tells the operator of a rollback that brought archives back
// and was then undone that the version it left runs with them in the site.
func (r *Runner) noteReturned(j *instance.Journal) {
	if j.BackupsReturned {
		r.notice("the rollback may have brought archives of the backup plugin back under the web root; none was lost: run 'kvsctl private-backups' to move them to the private volume again")
	}
}

// folderRe finds the folder in the serialized settings of the plugin.
var folderRe = regexp.MustCompile(`s:13:"backup_folder";s:[0-9]+:"([^"]*)";`)

// backupFolder reads the folder of the plugin on the host, "" for the
// default one, never through a link that leaves the site.
func (r *Runner) backupFolder() (string, error) {
	data, err := release.ReadBeneath(r.Inst.WebRoot, backupSettings, mib)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return "", nil
	case err != nil:
		return "", err
	}
	if m := folderRe.FindSubmatch(data); m != nil {
		return string(m[1]), nil
	}
	return "", nil
}

// planBackups tells, before anything is asked, what the upgrade will do to
// the archives of the plugin, from what the host shows of the site. It is
// an announcement: the move looks again, from inside the stack.
func (r *Runner) planBackups(plan *Plan, compose []byte) {
	if !mountsBackups(compose) {
		return
	}
	root, err := os.OpenRoot(r.Inst.WebRoot)
	if err != nil {
		return
	}
	defer root.Close()
	if _, err := root.Stat(backupPlugin); err != nil {
		return
	}
	folder, err := r.backupFolder()
	if err != nil {
		return
	}
	// The forms of the default folder, as the helper and the init step read
	// them: "/" alone is a folder of the operator.
	if folder != "" {
		folder = cmp.Or(strings.TrimRight(folder, "/"), "/")
	}
	if !slices.Contains([]string{"", siteBackups, "/PATH/" + siteBackups, siteMount + "/" + siteBackups}, folder) {
		return
	}
	plan.MovesBackups = true
	entries, err := fs.ReadDir(root.FS(), siteBackups)
	if err != nil {
		return
	}
	for _, e := range entries {
		info, err := e.Info()
		switch {
		case err != nil:
		case !info.Mode().IsRegular():
			plan.BackupsBlocked = true
		case e.Name() != ".htaccess":
			plan.BackupArchives++
			plan.BackupBytes += info.Size()
		}
	}
}

// BackupsMove says what the upgrade does to the archives of the backup
// plugin, for check and for the question of upgrade, "" when it does nothing.
func (p *Plan) BackupsMove() string {
	switch {
	case !p.MovesBackups:
		return ""
	case p.BackupsBlocked:
		return fmt.Sprintf("the KVS backup plugin will not move to its private volume: %s holds a folder or a link; move it elsewhere before the upgrade, or run 'kvsctl private-backups' once it is gone", siteBackups)
	case p.BackupArchives == 0:
		return "the KVS backup plugin moves to its private volume once the new version is healthy; the site has no archive to copy, its services stop for a moment"
	}
	return fmt.Sprintf("%s of the KVS backup plugin move from %s to a private volume once the new version is healthy; the site is down while they are copied, and they stay where they are when the volume has no room for the copy and %s more", backupUsage{Files: p.BackupArchives, Bytes: p.BackupBytes}, siteBackups, humanBytes(backupRoom))
}

// PrivateBackups moves the archives of the backup plugin to the private
// volume on their own, for a site whose upgrade could not: the same move,
// under a journal of its own that recover finishes.
func (r *Runner) PrivateBackups(ctx context.Context, state *instance.State) (err error) {
	defer func() { r.event(Event{Kind: KindDone, Err: err}) }()
	if err := r.backupsReady(state); err != nil {
		return err
	}
	if err := r.noJournal(state); err != nil {
		return err
	}
	found, err := r.inspectBackups(ctx)
	if err != nil {
		return fmt.Errorf("%w; nothing was changed", err)
	}
	if found.Plugin && (found.Place == "default" || found.Pending) && !r.Opts.Yes {
		r.start(StepConfirm, "Move the archives of the backup plugin?")
		if !r.Reporter.Confirm(ctx, fmt.Sprintf("Move %s of the KVS backup plugin from %s to the private volume? The site is down while they are copied.", found.Site, siteBackups)) {
			r.fail(StepConfirm, "cancelled")
			return errors.New("cancelled, nothing was changed")
		}
		r.done(StepConfirm, "yes")
	}
	ignored, err := r.failingBefore(ctx, "move")
	if err != nil {
		return err
	}
	if ctx.Err() != nil {
		return errors.New("interrupted, nothing was changed")
	}
	j := &instance.Journal{
		Action:  instance.ActionBackups,
		From:    state.Current,
		To:      state.Current,
		Phase:   instance.PhaseRecord,
		Log:     r.Opts.LogPath,
		Pins:    state.ReleaseImages[state.Current],
		Ignored: ignored,
	}
	if err := r.Inst.SaveJournal(j); err != nil {
		return fmt.Errorf("the journal could not be written: %w; nothing was changed", err)
	}
	kept, down := r.moveBackups(ctx, j)
	if err := r.backupsDown(state, j, down); err != nil {
		return err
	}
	r.dropJournal()
	if kept != nil {
		return fmt.Errorf("the archives of the backup plugin were not all moved to the private volume: %w; none was lost, the plugin still reaches its folder and the site is up", kept)
	}
	return nil
}

// CheckBackups says where the backup plugin keeps its archives, changing
// nothing. Archives still under the web root, an unfinished move, or a
// folder PHP or cron cannot use, are errors.
func (r *Runner) CheckBackups(ctx context.Context, state *instance.State) (string, error) {
	if err := r.backupsReady(state); err != nil {
		return "", err
	}
	found, err := r.inspectBackups(ctx)
	if err != nil {
		return "", err
	}
	const move = "run 'kvsctl private-backups' to move them"
	switch {
	case !found.Plugin:
		return "the site has no backup plugin", nil
	case found.Missing:
		return "", fmt.Errorf("the plugin is set to %s, which the volume does not hold: restore the kvs-backups volume of this site, or choose another folder in the plugin", found.Folder)
	case found.Pending:
		return "", errors.New("a move of the archives did not end: " + move)
	case found.Place == "default":
		return "", fmt.Errorf("%s in %s, under the web root: %s", found.Site, siteBackups, move)
	}
	if err := r.backupAccess(ctx, found.Folder); err != nil {
		return "", err
	}
	if found.Place == "custom" {
		return fmt.Sprintf("php-fpm and cron both use %s, a folder of your choice: keep it outside the web root", found.Folder), nil
	}
	return fmt.Sprintf("%s in the private volume, at %s, which php-fpm and cron both use", found.Store, found.Folder), nil
}

// backupsReady refuses the two commands on a stack without the volume, or
// one kvsctl knows no image of.
func (r *Runner) backupsReady(state *instance.State) error {
	switch {
	case state == nil || state.Current == "":
		return errors.New("kvsctl has no record of this stack: run 'kvsctl adopt' first")
	case !keepsBackups(r.Inst.DockerDir):
		return fmt.Errorf("%s has no private volume for the archives of the backup plugin: 'kvsctl upgrade' to 26.12.0 or newer adds it and moves them", state.Label(state.Current))
	}
	return nil
}
