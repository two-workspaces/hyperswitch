#!/usr/bin/perl
# Stand-in for a Superposition server on 127.0.0.1 only (perl-base ships in every Debian
# image). Hyperswitch v1.131.0 refuses to start unless Superposition answers its experiments
# request (the file fallback holds config but no experiments), so this answers POST
# /experiment-config with "no experiments" and everything else with 404; the router then
# reads config from the release's bundled superposition_seed.toml, as upstream intends.
# The SDK parses Last-Modified as RFC 3339 (smithy DateTimeWithOffset), not an HTTP date.
use strict;
use warnings;
use IO::Socket::INET;
my $port = $ARGV[0] || 8090;
my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Listen => 16, ReuseAddr => 1)
  or die "superposition stub: cannot listen on 127.0.0.1:$port: $!\n";
$SIG{PIPE} = 'IGNORE';
while (my $c = $server->accept) {
  $c->autoflush(1);
  local $SIG{ALRM} = sub { die "timeout\n" };
  eval {
    alarm 5;
    my $line = <$c> // '';
    my ($path) = $line =~ m{^\S+\s+(\S+)};
    my $len = 0;
    while (my $h = <$c>) {
      last if $h =~ /^\r?\n$/;
      $len = $1 if $h =~ /^content-length:\s*(\d+)/i;
    }
    read($c, my $body, $len) if $len;
    my ($status, $json) = (defined $path && $path =~ m{^/experiment-config(\?|$)})
      ? ('200 OK', '{"experiments":[],"experiment_groups":[]}')
      : ('404 Not Found', '{"message":"no Superposition server here; using the bundled seed file"}');
    print STDERR "superposition stub: $line" if $ENV{STUB_DEBUG};
    print $c "HTTP/1.1 $status\r\nContent-Type: application/json\r\nLast-Modified: 2026-01-01T00:00:00Z\r\n"
           . "Content-Length: " . length($json) . "\r\nConnection: close\r\n\r\n$json";
    alarm 0;
  };
  close $c;
}
