#!/usr/bin/env perl
# Narrow inputs for hashes.sh NARROW=true. Subcommands read stdin:
#   lock <member>...  Cargo.lock -> "<member>\t<sha256 of its package closure>"
#   manifest          root Cargo.toml minus [workspace.dependencies*] and the
#                     [workspace] members/exclude/default-members arrays
#   job <id>          workflow YAML minus every job under `jobs:` but <id>;
#                     fails when <id> is not a job
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);

my $cmd = shift @ARGV // '';
local $/;
my $in = <STDIN> // '';

if ($cmd eq 'lock') {
    my @blocks = split /^\[\[package\]\]\n/m, $in;
    shift @blocks;
    my (@pk, %by);
    for my $b (@blocks) {
        $b =~ s/\n\[(?!\[).*\z//s;
        $b =~ s/\s+\z/\n/;
        my ($n) = $b =~ /^name = "([^"]+)"/m;
        my ($v) = $b =~ /^version = "([^"]+)"/m;
        my ($s) = $b =~ /^source = "([^"]+)"/m;
        die "Cargo.lock package without name or version\n" unless defined $n && defined $v;
        my @d = $b =~ /^dependencies = \[\n(.*?)^\]/ms ? ($1 =~ /^ "([^"]+)",?$/mg) : ();
        push @pk, { name => $n, version => $v, source => $s // '', sha => sha256_hex($b), deps => \@d };
        push @{ $by{$n} }, $#pk;
    }
    for my $p (@pk) {
        my @edges;
        for my $d (@{ $p->{deps} }) {
            my ($dn, $dv, $ds) = $d =~ /^(\S+)(?: (\S+))?(?: \((.+)\))?$/
                or die "unparsable Cargo.lock dependency '$d' of $p->{name}\n";
            my @c = grep {
                (!defined $dv || $pk[$_]{version} eq $dv) && (!defined $ds || $pk[$_]{source} eq $ds)
            } @{ $by{$dn} || [] };
            die "Cargo.lock dependency '$d' of $p->{name} resolves to " . scalar(@c) . " packages\n" unless @c == 1;
            push @edges, $c[0];
        }
        $p->{edges} = \@edges;
    }
    for my $m (@ARGV) {
        my @start = grep { $pk[$_]{source} eq '' } @{ $by{$m} || [] };
        die "workspace member $m is not in Cargo.lock\n" unless @start == 1;
        my %seen = ($start[0] => 1);
        my @queue = @start;
        while (@queue) {
            my $i = shift @queue;
            for my $e (@{ $pk[$i]{edges} }) {
                next if $seen{$e}++;
                push @queue, $e;
            }
        }
        print "$m\t", sha256_hex(join "\n", sort map { $pk[$_]{sha} } keys %seen), "\n";
    }
} elsif ($cmd eq 'manifest') {
    my ($section, $skip_array) = ('', 0);
    for my $line (split /^/, $in) {
        if ($line =~ /^\s*\[\[?\s*([^\]]+?)\s*\]\]?\s*(#.*)?$/) {
            $section = $1;
            $skip_array = 0;
        }
        next if $section =~ /^workspace\.dependencies(\.|$)/;
        if ($section eq 'workspace') {
            if ($skip_array) {
                $skip_array = 0 if $line =~ /\]/;
                next;
            }
            if ($line =~ /^\s*(members|exclude|default-members)\s*=/) {
                $skip_array = 1 if $line !~ /\]/;
                next;
            }
        }
        print $line;
    }
} elsif ($cmd eq 'job') {
    my $id = shift @ARGV // die "job needs an id\n";
    my ($in_jobs, $cur, $found) = (0, '', 0);
    for my $line (split /^/, $in) {
        if ($line =~ /^(#|\s*$)/) {
            print $line if !$in_jobs || $cur eq '' || $cur eq $id;
            next;
        }
        if ($line =~ /^\S/) {
            $in_jobs = $line =~ /^jobs:\s*(#.*)?$/ ? 1 : 0;
            $cur = '';
            print $line;
            next;
        }
        if ($in_jobs && $line =~ /^  ([A-Za-z0-9_-]+):\s*(#.*)?$/) {
            $cur = $1;
            $found = 1 if $cur eq $id;
        }
        print $line if !$in_jobs || $cur eq '' || $cur eq $id;
    }
    die "workflow has no job '$id'\n" unless $found;
} else {
    die "usage: narrow.pl lock <member>... | manifest | job <id>\n";
}
