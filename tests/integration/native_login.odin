package integration

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
native_login_external :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	// No host login program or editor is reachable, even on a routing regression.
	set_cli_env(&cli, "PATH", cli.home)
	set_cli_env(&cli, "EDITOR", "/usr/bin/false")
	expect_exit(t, cli, 1, "-c", "command -v login")
	expect_exit(t, cli, 127, "-c", "login")

	external := fmt.tprintf("%s/login", cli.home)
	write_fixture(t, external, "#!/bin/sh\nprintf 'external %s\\n' \"$*\"\n")
	testing.expect_value(t, os.chmod(external, {.Read_User, .Execute_User}), nil)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "command -v login"),
		fmt.tprintf("%s\n", external),
	)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "type login"),
		fmt.tprintf("login is %s\n", external),
	)
	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "where login"),
		fmt.tprintf("%s\n", external),
	)
	for args in ([]string{"", "guest", "edit", "help", "--help", "-- edit", "edit --shell zsh"}) {
		cmd := fmt.tprintf("login %s", args)
		testing.expect_value(t, checked_cli(t, cli, "-c", cmd), fmt.tprintf("external %s\n", args))
	}

	testing.expect(t, !os.exists(fmt.tprintf("%s/.config/wayu/login.wy", cli.home)))
}

@(test)
native_login_edit :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	config := fmt.tprintf("%s/my config", cli.home)
	path := fmt.tprintf("%s/login.wy", config)
	set_cli_env(&cli, "WAYU_CONFIG_DIR", config)
	set_cli_env(&cli, "EDITOR", `sh "$HOME/editor" --wait`)
	set_cli_env(&cli, "VISUAL", "false")
	write_fixture(
		t,
		fmt.tprintf("%s/editor", cli.home),
		`test "$#" = 2 && test "$1" = --wait && test "$2" = "$WAYU_CONFIG_DIR/login.wy" && test -f "$2" || exit 1
printf 'echo login\n' > "$2"
`,
	)
	testing.expect_value(t, checked_cli(t, cli, "-lc", "echo ready"), "ready\n")
	testing.expect(t, strings.contains(checked_cli(t, cli, "login", "--help"), "login edit"))
	testing.expect(t, strings.contains(checked_cli(t, cli, "login", "edit", "-n"), path))
	expect_exit(t, cli, 64, "login", "edit", "other")
	expect_exit(t, cli, 64, "login", "bogus")
	testing.expect(t, !os.exists(config))

	checked_cli(t, cli, "login", "edit")
	if !os.exists(path) {
		testing.fail_now(t, "login edit did not create login.wy")
	}

	info, err := os.stat(path, context.temp_allocator)
	testing.expect(t, err == nil && info.mode == os.perm_number(0o600))
	testing.expect_value(t, read_fixture(t, path), "echo login\n")
	testing.expect_value(t, checked_cli(t, cli, "-c", "echo normal"), "normal\n")
	testing.expect_value(t, checked_cli(t, cli, "--login", "-c", "echo ready"), "login\nready\n")

	set_cli_env(&cli, "EDITOR", "")
	set_cli_env(&cli, "VISUAL", `sh -c 'printf "echo updated\n" > "$1"' editor`)
	set_cli_env(&cli, "PATH", fmt.tprintf("%s:/usr/bin:/bin", filepath.dir(cli.binary)))
	checked_cli(t, cli, "-c", "wayu login edit")
	testing.expect_value(t, checked_cli(t, cli, "-lc", "echo ready"), "updated\nready\n")
	backups, _ := os.glob(
		fmt.tprintf("%s/.local/share/wayu/backup/login.wy.backup.*", cli.home),
		context.temp_allocator,
	)
	testing.expect(t, len(backups) == 1 && read_fixture(t, backups[0]) == "echo login\n")

	set_cli_env(&cli, "VISUAL", "false")
	expect_exit(t, cli, 1, "login", "edit")
	set_cli_env(&cli, "VISUAL", "")
	testing.expect_value(t, checked_cli(t, cli, "login", "edit"), fmt.tprintf("%s\n", path))
}

@(test)
native_login_shell_targets :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	zdot := fmt.tprintf("%s/zsh files", cli.home)
	zlogin := fmt.tprintf("%s/.zlogin", zdot)
	zprofile := fmt.tprintf("%s/.zprofile", zdot)
	config := fmt.tprintf("%s/wayu", cli.home)
	xdg := fmt.tprintf("%s/xdg", cli.home)
	set_cli_env(&cli, "SHELL", "/bin/zsh")
	set_cli_env(&cli, "WAYU_CONFIG_DIR", config)
	set_cli_env(&cli, "ZDOTDIR", zdot)
	set_cli_env(&cli, "XDG_CONFIG_HOME", xdg)
	set_cli_env(&cli, "PATH", fmt.tprintf("%s:/usr/bin:/bin", filepath.dir(cli.binary)))
	set_cli_env(
		&cli,
		"EDITOR",
		`sh -c 'test "$#" = 1 && test -f "$1" && printf "%s\n" "$1"' editor`,
	)

	preview := checked_cli(t, cli, "login", "edit", "--shell", "zsh", "--dry-run")
	testing.expect(t, strings.contains(preview, zlogin) && !os.exists(zdot))
	_, message, status := cli_streams(t, cli, "-c", "wayu login --shell zsh edit")
	testing.expect_value(t, status, 64)
	testing.expect(t, strings.contains(message, "login edit --shell zsh"))
	expect_exit(t, cli, 64, "login", "--shell", "zsh", "edit")
	expect_exit(t, cli, 64, "--shell", "zsh", "login", "edit")
	expect_exit(t, cli, 64, "login", "edit", "--shell", "bogus")
	expect_exit(t, cli, 64, "login", "edit", "--shell")
	testing.expect(t, !os.exists(zdot) && !os.exists(config))

	testing.expect_value(
		t,
		checked_cli(t, cli, "-c", "wayu login edit --shell zsh"),
		fmt.tprintf("%s\n", zlogin),
	)
	write_fixture(t, zprofile, "# existing profile\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "login", "edit", "--shell", "zsh"),
		fmt.tprintf("%s\n", zlogin),
	)
	testing.expect_value(t, os.remove(zlogin), nil)
	testing.expect_value(
		t,
		checked_cli(t, cli, "login", "edit", "--shell", "zsh"),
		fmt.tprintf("%s\n", zprofile),
	)
	testing.expect(t, !os.exists(zlogin))

	profile := fmt.tprintf("%s/.profile", cli.home)
	write_fixture(t, profile, "# existing profile\n")
	testing.expect_value(
		t,
		checked_cli(t, cli, "login", "edit", "--shell", "bash"),
		fmt.tprintf("%s\n", profile),
	)
	testing.expect(t, !os.exists(fmt.tprintf("%s/.bash_profile", cli.home)))
	fish := fmt.tprintf("%s/fish/config.fish", xdg)
	testing.expect_value(
		t,
		checked_cli(t, cli, "login", "edit", "--shell", "fish"),
		fmt.tprintf("%s\n", fish),
	)
	testing.expect(t, strings.contains(read_fixture(t, fish), "if status is-login"))
	write_fixture(t, fish, "# existing fish configuration\n")
	checked_cli(t, cli, "login", "edit", "--shell", "fish")
	testing.expect_value(t, read_fixture(t, fish), "# existing fish configuration\n")
	testing.expect(t, !os.exists(config))

	testing.expect_value(
		t,
		checked_cli(t, cli, "login", "edit"),
		fmt.tprintf("%s/login.wy\n", config),
	)
}

@(test)
native_login_upgrade :: proc(t: ^testing.T) {
	for edit_first in ([]bool{false, true}) {
		cli := new_cli(t)
		defer os.remove_all(cli.home)

		set_cli_env(&cli, "EDITOR", "true")
		config := fmt.tprintf("%s/.config/wayu", cli.home)
		old := fmt.tprintf("%s/login.wayu", config)
		path := fmt.tprintf("%s/login.wy", config)
		testing.expect_value(t, os.make_directory_all(config), nil)
		write_fixture(t, old, "echo previous\n")
		checked_cli(t, cli, "login", "edit", "--dry-run")
		testing.expect_value(t, checked_cli(t, cli, "-c", "echo normal"), "normal\n")
		testing.expect(t, os.exists(old) && !os.exists(path))

		out, notice, status := cli_streams(
			t,
			cli,
			"login" if edit_first else "-lc",
			"edit" if edit_first else "echo ready",
		)
		testing.expect_value(t, status, 0)
		testing.expect(
			t,
			strings.contains(notice, "login.wayu") && strings.contains(notice, "login.wy"),
		)
		if !edit_first {
			testing.expect_value(t, out, "previous\nready\n")
		}

		testing.expect(t, !os.exists(old) && os.exists(path))
		testing.expect_value(t, checked_cli(t, cli, "-lc", "echo ready"), "previous\nready\n")
		backups, _ := os.glob(
			fmt.tprintf("%s/.local/share/wayu/backup/login.wayu.backup.*", cli.home),
			context.temp_allocator,
		)
		testing.expect(t, len(backups) == 1 && read_fixture(t, backups[0]) == "echo previous\n")

		write_fixture(t, old, "echo stale\n")
		testing.expect_value(t, checked_cli(t, cli, "-lc", "echo ready"), "previous\nready\n")
		testing.expect_value(t, read_fixture(t, old), "echo stale\n")
	}
}

@(test)
native_login_invalid_target :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	config := fmt.tprintf("%s/.config/wayu", cli.home)
	target := fmt.tprintf("%s/elsewhere", cli.home)
	set_cli_env(&cli, "EDITOR", "touch")
	testing.expect_value(t, os.make_directory_all(config), nil)
	testing.expect_value(t, os.symlink(target, fmt.tprintf("%s/login.wy", config)), nil)
	expect_exit(t, cli, 73, "login", "edit")
	testing.expect(t, !os.exists(target))
}

@(test)
native_login_upgrade_fallback :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	config := fmt.tprintf("%s/.config/wayu", cli.home)
	data := fmt.tprintf("%s/.local/share/wayu", cli.home)
	testing.expect_value(t, os.make_directory_all(config), nil)
	testing.expect_value(t, os.make_directory_all(data), nil)
	old := fmt.tprintf("%s/login.wayu", config)
	path := fmt.tprintf("%s/login.wy", config)
	target := fmt.tprintf("%s/my-dotfile", config)
	write_fixture(t, target, "echo previous\n")
	testing.expect_value(t, os.symlink("my-dotfile", old), nil)
	// Make the backup directory unavailable without relying on user privileges.
	blocker := fmt.tprintf("%s/backup", data)
	write_fixture(t, blocker, "busy")
	set_cli_env(&cli, "EDITOR", "false")
	expect_exit(t, cli, 74, "login", "edit")
	out, err, status := cli_streams(t, cli, "-lc", "echo ready")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, out, "previous\nready\n")
	testing.expect(t, strings.contains(err, "cannot back up"))
	testing.expect(t, os.exists(old) && !os.exists(path))

	testing.expect_value(t, os.remove(blocker), nil)
	out, err, status = cli_streams(t, cli, "-lc", "echo ready")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, out, "previous\nready\n")
	link, read_err := os.read_link(path, context.temp_allocator)
	testing.expect(t, read_err == nil && link == "my-dotfile")
	testing.expect(t, !os.exists(old))
	testing.expect_value(t, read_fixture(t, target), "echo previous\n")
}
