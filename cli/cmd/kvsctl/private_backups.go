package main

import (
	"context"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/MaximeMichaud/KVS-install/cli/internal/instance"
	"github.com/MaximeMichaud/KVS-install/cli/internal/upgrade"
)

func init() { register(privateBackupsCmd) }

func privateBackupsCmd() *cobra.Command {
	var check bool
	var waits timeouts
	cmd := &cobra.Command{
		Use:   "private-backups",
		Short: "Move the archives of the KVS backup plugin to their private volume",
		Long: "Move the archives of the KVS backup plugin out of the web root, to the\n" +
			"private volume the stack has from 26.12.0 on. An upgrade does it by\n" +
			"itself once the new version is healthy: this command is for a move it\n" +
			"could not make, and says why when it still cannot. Nginx, PHP-FPM and\n" +
			"cron are stopped while the archives are copied, so the site is down\n" +
			"meanwhile. Each archive is copied, verified, and only then removed from\n" +
			"the site. A folder of your choice in the plugin is left as it is.\n" +
			"\n" +
			"With --check nothing changes: kvsctl says where the archives are and\n" +
			"tries the folder from both PHP-FPM and cron. It exits 1 when they are\n" +
			"still under the web root, or when one of the two cannot use the folder.",
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if check {
				ctx, cancel := signalContext()
				defer cancel()
				return checkPrivateBackups(ctx)
			}
			g := newGuard("the move stops, unless it has begun: it then runs to its end", map[string]string{upgrade.StepBackups: movingBackups})
			s, err := openSession("private-backups", g, sessionOptions{screen: true})
			if err != nil {
				return err
			}
			return s.finish(func() error {
				state, err := s.inst.LoadState()
				if err != nil {
					return err
				}
				runner, err := newRunner(s.inst, "")
				if err != nil {
					return err
				}
				defer runner.Docker.Close()
				if err := s.engineReady(runner.Docker, "interrupted, nothing was changed"); err != nil {
					return err
				}
				waits.set(&runner.Opts)
				title := fmt.Sprintf("KVS stack · %s · private backups", s.inst.Domain())
				return s.runScreen(runner, title, []string{upgrade.StepConfirm, upgrade.StepBackups}, func(ctx context.Context) error {
					return runner.PrivateBackups(ctx, state)
				})
			}())
		},
	}
	cmd.Flags().BoolVar(&check, "check", false, "change nothing: say where the archives are and whether PHP-FPM and cron can use that folder")
	waits.flags(cmd)
	return cmd
}

// movingBackups names, for an interrupt, the move no interrupt stops: the
// services are down until it ends.
const movingBackups = "move of the plugin backups"

// checkPrivateBackups takes no lock and writes nothing, like check.
func checkPrivateBackups(ctx context.Context) error {
	inst, err := instance.Detect(flagRoot)
	if err != nil {
		return err
	}
	if err := refuseInterrupted(inst); err != nil {
		return err
	}
	state, err := inst.LoadState()
	if err != nil {
		return err
	}
	runner, err := newRunner(inst, "")
	if err != nil {
		return err
	}
	defer runner.Docker.Close()
	where, err := runner.CheckBackups(ctx, state)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintln(stdout, "Plugin backups: "+where)
	return nil
}
