use super::*;

mod dispatch;
mod rendering;

#[test]
fn every_advertised_command_parses_with_global_options() {
    Cli::command().debug_assert();
    let cases: &[&[&str]] = &[
        &["top"],
        &["findings"],
        &["alerts"],
        &["host"],
        &["storage"],
        &["repos"],
        &["tab", "activity/timeline", "--default"],
        &["doctor"],
        &["tools"],
        &["call", "aetower_host_summary"],
        &["install"],
        &["uninstall"],
        &["completions", "bash"],
        &["man"],
    ];
    let command = Cli::command();
    let mut names: Vec<_> = command
        .get_subcommands()
        .map(|cmd| cmd.get_name())
        .collect();
    let mut tested = Vec::new();
    for args in cases {
        tested.push(args[0]);
        // Parse only. In particular these tests never touch /usr/local/bin.
        let cli = Cli::try_parse_from(
            ["aetower", "--socket", "private path"]
                .into_iter()
                .chain(args.iter().copied())
                .chain(["--json"]),
        )
        .unwrap();
        assert!(cli.json);
        assert_eq!(
            cli.socket.as_deref(),
            Some(std::path::Path::new("private path"))
        );
    }
    names.sort_unstable();
    tested.sort_unstable();
    assert_eq!(names, tested);
}

#[test]
fn defaults_and_invalid_arguments_are_checked_before_dispatch() {
    let parse =
        |args: &[&str]| Cli::try_parse_from(std::iter::once("aetower").chain(args.iter().copied()));
    assert!(matches!(
        parse(&["top"]).unwrap().command,
        Command::Top { limit: 10 }
    ));
    assert!(matches!(
        parse(&["repos"]).unwrap().command,
        Command::Repos { limit: 40 }
    ));
    let cli = parse(&["storage", "--watch", "3"]).unwrap();
    assert_eq!(cli.watch, Some(3));
    assert!(
        matches!(cli.command, Command::Storage { refresh: false, refresh_mode } if refresh_mode == "fast_changed_only")
    );
    for args in [
        &["call"][..],
        &["tab"],
        &["completions", "unknown"],
        &["top", "--limit", "-1"],
        &["repos", "--limit", "bad"],
        &["--watch", "soon", "host"],
    ] {
        assert!(parse(args).is_err(), "{args:?}");
    }
}

#[test]
fn local_failures_have_a_distinct_exit_code() {
    assert_eq!(run_tab(" /not-a-workspace/subtab/ ", true), exit::LOCAL);
    assert_eq!(local_result(Err("fixture".to_owned())), exit::LOCAL);
    assert_eq!(local_result(Ok("fixture".to_owned())), exit::OK);
    let status = Cli::try_parse_from(["aetower", "--help"]).err().unwrap();
    assert_eq!(status.kind(), clap::error::ErrorKind::DisplayHelp);
}

#[test]
fn man_page_and_completions_include_operator_commands() {
    let mut man = Vec::new();
    clap_mangen::Man::new(Cli::command())
        .render(&mut man)
        .unwrap();
    assert!(String::from_utf8(man).unwrap().contains("doctor"));
    let mut script = Vec::new();
    clap_complete::generate(
        clap_complete::Shell::Bash,
        &mut Cli::command(),
        "aetower",
        &mut script,
    );
    assert!(String::from_utf8(script).unwrap().contains("alerts"));
}
