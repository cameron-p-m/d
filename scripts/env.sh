d() {
    case "$1" in
        # Stack commands print status for humans and must stream directly;
        # eval'ing them would execute the output and swallow exit codes.
        create|squash|submit|sync|continue|abort)
            ~/.d/d "$@"
            ;;
        # Navigation commands print shell code (e.g. `cd /path`) to eval.
        *)
            output="$(~/.d/d ${@})"
            eval "${output}"
            ;;
    esac
}
