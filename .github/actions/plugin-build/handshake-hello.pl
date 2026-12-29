use strict;
use warnings;
use IO::Socket::UNIX;
use POSIX qw(_exit);

my ($bin, $sock) = @ARGV;
my $srv = IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $sock, Listen => 1) or die "listen: $!";
my $pid = fork() // die "fork: $!";
if ($pid == 0) {
  open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null");
  exec("/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=/nonexistent", "ORCA_PLUGIN_SOCKET=$sock", $bin) or _exit(127);
}
local $SIG{ALRM} = sub { kill("KILL", $pid); print "TIMEOUT\n"; exit 0 };
local $SIG{CHLD} = sub { waitpid($pid, 0); print((($? >> 8) == 127 || ($? >> 8) == 126) ? "NOEXEC\n" : "NOHELLO\n"); exit 0 };
alarm 30;
my $c = $srv->accept or die "accept: $!";
$SIG{CHLD} = "DEFAULT";
my $buf = "";
while (sysread($c, my $chunk, 65536)) {
  $buf .= $chunk;
  if ($buf =~ /"version"\s*:\s*"([^"]*)"/) { print "$1\n"; kill("KILL", $pid); exit 0 }
}
kill("KILL", $pid); print "NOHELLO\n";
