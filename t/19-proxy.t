use strict;
use warnings;

use lib 't/lib';

use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojo::UserAgent;
use Mojolicious;
use Test::More;
use Time::HiRes ();
use InternetData;
use InternetDataTest;

# A client behind an HTTPS proxy. From Mojolicious 9.56 the request inside the tunnel is
# given a time limit of its own once the proxy has answered, taken from the user agent
# rather than from the call, so a transfer and a call's own timeout are checked here.

my ($origin_port, $storage_port, @seen, $connects, $proxy_login);

# A database that takes longer to arrive than the client's timeout.
my $CHUNK = 'x' x 1024;

# The one address the origin takes its time over.
my $SLOW = '4.4.4.4';

my $app = Mojolicious->new;
$app->log->level('fatal');
$app->routes->get('/api/v2/database/download' => sub {
    my $c = shift;
    $c->res->headers->location("https://127.0.0.1:$storage_port/dataset");
    $c->rendered(302);
});
$app->routes->get('/dataset' => sub {
    my $c = shift;
    my $left = 8;
    $c->res->headers->content_length($left * length $CHUNK);
    $c->write;
    my $id;
    $id = Mojo::IOLoop->recurring(0.25 => sub {
        $c->write($CHUNK);
        Mojo::IOLoop->remove($id) unless --$left;
    });
    $c->on(finish => sub { Mojo::IOLoop->remove($id) });
});
$app->routes->get('/*ip' => sub {
    my $c = shift;
    my $ip = $c->param('ip');
    push @seen, [$c->tx->connection, $c->req->headers->proxy_authorization];
    return $c->render(json => InternetDataTest::lookup(ip => $ip)) unless $ip eq $SLOW;
    $c->render_later;
    Mojo::IOLoop->timer(2.5 => sub { $c->render(json => InternetDataTest::lookup(ip => $ip)) if $c->tx });
});
# An https:// listener takes Mojolicious's own test certificate.
my $origin = Mojo::Server::Daemon->new(app => $app, silent => 1, listen => [('https://127.0.0.1') x 2]);
$origin->start;
# Storage is a host of its own, so a transfer opens a connection of its own.
($origin_port, $storage_port) = @{ $origin->ports };

# The least CONNECT proxy: it notes the login it was given, then passes bytes along.
my $proxy_id = Mojo::IOLoop->server({ address => '127.0.0.1' } => sub {
    my ($loop, $client) = @_;
    my ($head, $up) = ('');
    $client->on(read => sub {
        my ($stream, $bytes) = @_;
        return $up->write($bytes) if $up;
        $head .= $bytes;
        return unless $head =~ /\r\n\r\n\z/;
        $connects++;
        my ($port) = $head =~ /^CONNECT \S+:(\d+) /;
        ($proxy_login) = $head =~ /^Proxy-Authorization: (\S.*?)\r$/mi;
        Mojo::IOLoop->client({ address => '127.0.0.1', port => $port } => sub {
            my ($loop, $err, $server) = @_;
            die "the proxy cannot reach the origin: $err" if $err;
            $up = $server;
            $server->on(read => sub { $client->write($_[1]) });
            $server->on(close => sub { $client->close });
            $client->on(close => sub { $server->close });
            $client->write("HTTP/1.1 200 Connection established\r\n\r\n");
        });
    });
});
my $proxy_port = Mojo::IOLoop->acceptor($proxy_id)->port;

# A client with an agent of its own, so its first request opens a tunnel.
sub client {
    my $ua = Mojo::UserAgent->new(insecure => 1);
    $ua->proxy->https("http://puser:psecret\@127.0.0.1:$proxy_port");
    return InternetData->new(
        api_key => 'k', base_url => "https://127.0.0.1:$origin_port", retries => 0, cache_size => 0,
        ua => $ua, @_,
    );
}

# The answer or the error a promise settles with, and how long that took.
sub settle {
    my ($promise) = @_;
    my ($value, $error);
    my $began = Time::HiRes::time();
    $promise->then(sub { $value = shift }, sub { $error = shift })->wait;
    return ($value, $error, Time::HiRes::time() - $began);
}

# Mojolicious 9.55 sent a proxy's user name and password to the server behind it too, on
# every request but the first of a connection, which is why Makefile.PL requires a later one.
subtest "a proxy's login is the proxy's alone" => sub {
    my $client = client(timeout => 10);
    ($connects, @seen) = (0);
    for my $ip ('8.8.8.8', '1.1.1.1', '9.9.9.9') {
        my (undef, $error) = settle($client->lookup_p($ip));
        is $error, undef, "$ip is answered through the proxy";
    }
    is scalar @seen, 3, 'each reached the origin';
    is $connects, 1, 'on one connection, or a second request would prove nothing';
    like $proxy_login, qr/\ABasic /, 'the proxy was given its login';
    is_deeply [map { $_->[1] } @seen], [undef, undef, undef], 'the origin never was';
};

subtest 'a transfer is not cut off at the timeout' => sub {
    my ($bytes, $error, $took) = settle(client(timeout => 1)->database->download_bytes_p('bogon_ip_v1', 'csvgz'));
    is $error, undef, 'no error';
    is length($bytes // ''), 8 * length $CHUNK, 'it arrives whole';
    cmp_ok $took, '>', 1.5, 'having taken longer than the timeout';
};

subtest 'a lookup is still bounded by the timeout' => sub {
    my (undef, $error, $took) = settle(client(timeout => 1)->lookup_p($SLOW));
    is $error && $error->message, 'Request timeout', "the client's timeout fires";
    cmp_ok $took, '<', 2.4, 'before the origin answers';
};

subtest "a call's own timeout below the client's is kept" => sub {
    my (undef, $error, $took) = settle(client(timeout => 10)->lookup_p($SLOW, timeout => 1));
    is $error && $error->message, 'Request timeout', "the call's timeout fires";
    cmp_ok $took, '<', 2.4, 'before the origin answers';
};

subtest "a call's own timeout above the client's is kept" => sub {
    for my $timeout (10, 0) {
        my ($answer, $error) = settle(client(timeout => 1)->lookup_p($SLOW, timeout => $timeout));
        is $error, undef, "timeout => $timeout: no error";
        is $answer && $answer->ip, $SLOW, "timeout => $timeout: the lookup is answered";
    }
};

done_testing();
