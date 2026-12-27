#!/usr/bin/perl
use strict;
use warnings;

my ($mode, $slot, $repo) = @ARGV;
die "usage: mtimes.pl restore|record <slot> [repo]\n"
  unless defined $slot && ($mode eq 'restore' || $mode eq 'record');
$repo //= '.';
chomp(my $top = `git -C '$repo' rev-parse --show-toplevel 2>/dev/null`);
exit 0 if $? != 0 || $top eq '';
chdir $top or die "chdir $top: $!\n";
my $list = "$slot/.src-mtimes";

sub git_z {
    my @cmd = @_;
    open(my $fh, '-|', 'git', '-c', 'core.quotePath=false', @cmd) or die "git @cmd: $!\n";
    local $/ = "\0";
    my @out = map { chomp; $_ } <$fh>;
    close $fh or die "git @cmd failed\n";
    return @out;
}

my @tree;
for (git_z('ls-tree', '-r', '-t', '-z', 'HEAD')) {
    my ($meta, $path) = split /\t/, $_, 2;
    my ($perm, $type, $sha) = split / /, $meta;
    next if $perm eq '160000';
    push @tree, { path => $path, sha => $sha, link => $perm eq '120000' };
}

my %dirty;
for my $p (git_z('diff', '--name-only', '-z', 'HEAD')) {
    $dirty{$p} = 1;
    $dirty{$p} = 1 while $p =~ s{/[^/]*$}{};
}

if ($mode eq 'restore') {
    my %old;
    if (open(my $fh, '<', $list)) {
        while (<$fh>) {
            chomp;
            my ($sha, $t, $path) = split /\t/, $_, 3;
            $old{$path} = [$sha, $t] if defined $path;
        }
        close $fh;
    }
    unlink $list;
    my $links_moved = grep { $_->{link} && (!$old{$_->{path}} || $old{$_->{path}}[0] ne $_->{sha}) } @tree;
    my $trust = %old && !$links_moved;
    my $now = time;
    my $fresh = 0;
    for my $e (@tree) {
        next if $e->{link};
        my $o = $old{$e->{path}};
        my $t = ($trust && $o && $o->[0] eq $e->{sha} && !$dirty{$e->{path}}) ? $o->[1] : $now;
        $fresh++ if $t == $now;
        utime($t, $t, $e->{path});
    }
    my $why = !%old ? 'no recorded checkout' : $links_moved ? 'a tracked symlink changed' : 'restored';
    printf "source mtimes: %d of %d tracked paths stamped now (%s)\n", $fresh, scalar(grep { !$_->{link} } @tree), $why;
    exit 0;
}

my @edited = grep { $dirty{$_->{path}} && !$_->{link} && -f $_->{path} } @tree;
if (@edited) {
    my $pid = open(my $hash, '-|') // die "fork: $!\n";
    if (!$pid) {
        open(my $in, '|-', 'git', 'hash-object', '--stdin-paths') or die "git hash-object: $!\n";
        print $in "$_->{path}\n" for @edited;
        close $in or die "git hash-object failed\n";
        exit 0;
    }
    my @shas = <$hash>;
    close $hash or die "git hash-object failed\n";
    chomp @shas;
    $edited[$_]{sha} = $shas[$_] for 0 .. $#edited;
    $_->{edited} = 1 for @edited;
}
my $tmp = "$list.tmp.$$";
open(my $out, '>', $tmp) or die "write $tmp: $!\n";
for my $e (@tree) {
    my @st = lstat $e->{path} or next;
    my $sha = ($dirty{$e->{path}} && !$e->{edited}) ? 'dirty' : $e->{sha};
    print $out "$sha\t$st[9]\t$e->{path}\n";
}
close $out or die "write $tmp: $!\n";
rename $tmp, $list or die "rename $tmp: $!\n";
