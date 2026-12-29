#!/usr/bin/env bash
# Usage: handshake-version.sh <binary> <expected-version>
# Accepts the plugin's ORCA_PLUGIN_SOCKET connection, reads its Hello frame and
# compares the version it reports. Exits 0 on match, 1 on mismatch or no Hello,
# 2 when the binary cannot run on this host (cross-built target).
set -euo pipefail
bin=$1 want=$2
dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/hello.XXXXXX")
trap 'rm -rf "$dir"' EXIT
sock="$dir/s"
got=$(/usr/bin/env perl -MIO::Socket::UNIX -MPOSIX=_exit -e '
  my ($bin, $sock) = @ARGV;
  my $srv = IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $sock, Listen => 1) or die "listen: $!";
  my $pid = fork() // die "fork: $!";
  if ($pid == 0) {
    open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null");
    exec("/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=/nonexistent", "ORCA_PLUGIN_SOCKET=$sock", $bin) or _exit(127);
  }
  local $SIG{ALRM} = sub { kill("KILL", $pid); print "TIMEOUT\n"; exit 0 };
  local $SIG{CHLD} = sub { waitpid($pid, 0); print(($? >> 8) == 127 ? "NOEXEC\n" : "NOHELLO\n"); exit 0 };
  alarm 30;
  my $c = $srv->accept or die "accept: $!";
  $SIG{CHLD} = "DEFAULT";
  my $buf = "";
  while (sysread($c, my $chunk, 65536)) {
    $buf .= $chunk;
    if ($buf =~ /"version"\s*:\s*"([^"]*)"/) { print "$1\n"; kill("KILL", $pid); exit 0 }
  }
  kill("KILL", $pid); print "NOHELLO\n";
' "$bin" "$sock" 2>/dev/null) || true
case "$got" in
  NOEXEC) exit 2 ;;
  "$want") echo "$bin: handshake version $got"; exit 0 ;;
  *) echo "::error title=handshake version::$(basename "$bin") reports '${got}' in its handshake, expected '${want}'"; exit 1 ;;
esac
