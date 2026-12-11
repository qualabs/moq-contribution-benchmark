#!/usr/bin/perl
# Cuts the link for each outage of a schedule, then exits.
#
# Usage: outage-toggler <pidfile> <anchor_ns> <netem change line>... < schedule
#
# The schedule has one `<start_us> <duration_us>` line per outage, counted from
# anchor_ns (CLOCK_REALTIME, the phase's applied instant). Each netem change line
# is a `qdisc change` of one direction's netem with every parameter but its loss;
# an edge sends each of them with `loss 100%` (cut) or `loss 0%` (restore) to a
# single `tc -batch -`, so both directions switch microseconds apart and a toggle
# costs no fork. Edges are slept to on the absolute clock, so a late edge does
# not delay the ones after it.
#
# Every edge is logged as
#   [outage] cut|restore <n>/<total> target_ns=<ns> sent_ns=<ns> applied_by_ns=<ns> late_ms=<ms>[ stopped]
# target_ns is the schedule's instant, sent_ns when the lines went to tc, and
# applied_by_ns when tc answered a `qdisc show` of the last netem's device sent
# after them, reporting the netem with the edge's loss: tc runs a batch in
# order, so both directions had changed by then. An edge with no such answer
# within ACK_TIMEOUT_S logs applied_by_ns=none and the schedule goes on; its
# answer, when it comes, is skipped, so it is never taken for a later edge's.
# `stopped` marks the restore SIGTERM brought forward, sent before its target.
#
# The pidfile is written once tc is ready, which bandwidth.sh waits for before
# it reports the change applied, and removed on exit. SIGTERM ends the schedule
# early, restoring the link first; bandwidth.sh waits for the pidfile to go
# before changing the qdisc, so a toggle never lands on the next phase's netem.
use strict;
use warnings;
use IO::Handle;
use IO::Select;
use IPC::Open2;
use Time::HiRes qw(clock_gettime nanosleep CLOCK_REALTIME);

use constant ACK_TIMEOUT_S => 1;

my ($pidfile, $anchor_ns, @netems) = @ARGV;
die "usage: outage-toggler <pidfile> <anchor_ns> <netem change line>... < schedule\n"
    unless @netems;
my ($ack_device) = $netems[-1] =~ /\bdev (\S+)/ or die "no device in '$netems[-1]'\n";

my @outages = map { [split] } grep { /\S/ } <STDIN>;

my $stopping = 0;
$SIG{TERM} = sub { $stopping = 1 };
END { unlink($pidfile) if defined $pidfile }

STDOUT->autoflush(1);
my $tc_pid = open2(my $tc_out, my $tc_in, 'tc', '-force', '-batch', '-');
$tc_in->autoflush(1);
my $tc_answers = IO::Select->new($tc_out);
my ($pending, $answers_owed) = ('', 0);
open(my $pid, '>', $pidfile) or die "cannot write $pidfile: $!\n";
print $pid "$$\n";
close($pid);

my ($run, $latest_ns) = (0, 0);
for my $index (0 .. $#outages) {
    my ($start_us, $duration_us) = @{ $outages[$index] };
    my $start_ns = $anchor_ns + $start_us * 1000;
    my $label = ($index + 1) . '/' . scalar(@outages);
    last unless sleep_until($start_ns);
    toggle('cut', '100%', $start_ns, $label);
    sleep_until($start_ns + $duration_us * 1000);
    toggle('restore', '0%', $start_ns + $duration_us * 1000, $label);
    $run++ unless $stopping;
    last if $stopping;
}
close($tc_in);
waitpid($tc_pid, 0);

printf "[netem] outages %s: %d of %d run, latest edge %.3f ms late, anchor_ns=%s\n",
    $stopping ? 'stopped' : 'ended', $run, scalar(@outages), $latest_ns / 1e6, $anchor_ns;

sub now_ns { return int(clock_gettime(CLOCK_REALTIME) * 1e9) }

# Sleeps until the instant; false when SIGTERM arrived first.
sub sleep_until {
    my ($target_ns) = @_;
    while (!$stopping) {
        my $left_ns = $target_ns - now_ns();
        return 1 if $left_ns <= 0;
        nanosleep($left_ns);
    }
    return 0;
}

sub toggle {
    my ($edge, $loss, $target_ns, $label) = @_;
    my $sent_ns = now_ns();
    print $tc_in map({ "$_ loss $loss\n" } @netems), "qdisc show dev $ack_device\n";
    my $applied_by_ns = read_answer($loss);
    my $late_ns = ($applied_by_ns // $sent_ns) - $target_ns;
    $latest_ns = $late_ns if $late_ns > $latest_ns;
    printf "[outage] %s %s target_ns=%s sent_ns=%s applied_by_ns=%s late_ms=%.3f%s\n",
        $edge, $label, $target_ns, $sent_ns, $applied_by_ns // 'none', $late_ns / 1e6,
        $stopping ? ' stopped' : '';
}

# The instant tc reported this edge's netem with the edge's loss (`loss 100%`,
# or no loss for 0%), or undef when it did not within ACK_TIMEOUT_S. A signal
# that wakes the wait does not end it.
sub read_answer {
    my ($loss) = @_;
    my $deadline_ns = now_ns() + ACK_TIMEOUT_S * 1_000_000_000;
    while (1) {
        while ($pending =~ s/^([^\n]*)\n//) {
            my $line = $1;
            next unless $line =~ /^qdisc netem /;
            if ($answers_owed) {
                $answers_owed--;
                next;
            }
            my $applied = $loss eq '0%' ? $line !~ / loss / : $line =~ / loss \Q$loss\E/;
            return $applied ? now_ns() : undef;
        }
        my $left_s = ($deadline_ns - now_ns()) / 1e9;
        last if $left_s <= 0;
        next unless $tc_answers->can_read($left_s);
        last unless sysread($tc_out, $pending, 4096, length $pending);
    }
    $answers_owed++;
    return undef;
}
