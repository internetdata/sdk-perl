use strict;
use warnings;

use lib 't/lib';

use Mojo::UserAgent;
use Test::More;
use InternetData;
use InternetDataIntegration::Staging qw(PROD STAGING client facts key skip_reason);

# The published distribution looking an address, an AS and a domain up: without a
# key against production and staging, and with the CI key against staging.
#
# Nothing here pins a field COUNT. A keyed answer is asserted as a superset of the
# keyless one, so a pricing change stays a pricing change instead of arriving as
# a red SDK build. What an answer must satisfy whatever the plan: a served flag
# reads as 0 or 1 rather than undef, and a field a key adds is ABSENT without one
# rather than false.

# A stable address, the one the README teaches.
use constant PROBE => '146.70.116.130';

# A keyed answer is whole or capped. The CI key's organization is on the free plan and usually has
# the day's full lookups spent, so a lookup EITHER answers with cap_reached false OR raises a
# quota_exceeded whose result is the basics with cap_reached true. Returns the answer and whether
# it was capped; anything else the call raised is fatal.
sub answer_or_capped {
    my ($what, $run) = @_;
    my $result = eval { $run->() };
    return ($result, 0) if $result;
    my $error = $@;
    BAIL_OUT("$what: " . (ref $error ? $error->kind . " $error" : $error))
        unless ref $error && $error->isa('InternetData::Error') && $error->kind eq 'quota_exceeded' && $error->result;
    is($error->status, 200, "$what: a capped answer raises with its status");
    is($error->retryable, 0, "$what: and is not retryable");
    return ($error->result, 1);
}

for my $env ([production => PROD], [staging => STAGING]) {
    my ($name, $base) = @$env;

    subtest "a lookup without a key answers the basics on $name" => sub {
        my $client = client(base_url => $base, api_key => undef, cache_size => 0);
        my $result = $client->lookup(PROBE);

        is($result->ip, PROBE, 'the wire answered about the address asked for');
        is($result->is_bogon, 0, 'and no bogon');
        for my $flag (qw(is_tor is_relay is_anycast)) {
            like($result->$flag // 'undef', qr/\A[01]\z/, "$flag is served as 0 or 1");
        }
        # A paid plan's flags: served, they read 0 or 1, and the basics may not carry them, which
        # reads as undef and never as false.
        for my $flag (qw(is_bot is_carrier is_satellite is_ssh is_smtp is_web is_dns_resolver is_bittorrent)) {
            like($result->$flag // 'absent', qr/\A(?:[01]|absent)\z/, "$flag reads as 0, 1 or absent");
        }
        ok(length $result->location->{country}, 'location names the country');
        # company and abuse are a paid plan's or a free key's full answers': a keyless answer carries neither,
        # which reads as undef and never as an empty object.
        is($result->has('company'), 0, 'company is not in the basics, so it is absent');
        is($result->company, undef, 'and reads as undef');
        is($result->has('abuse'), 0, 'and so is the abuse contact');
        # undef, 0 and '' are all false in Perl, which is exactly why these are
        # asserted on PRESENCE rather than on the value.
        is($result->has('is_hosting'), 0, 'is_hosting is not in the basics, so it is absent');
        is($result->is_hosting, undef, 'and reads as undef rather than as false');
        is($result->has('vpn'), 0, 'and so is the VPN detail');
        ok(!exists $result->location->{city}, 'and the city inside location');

        my $as = $client->lookup_asn(9009);
        is($as->asn, 9009, 'an AS answers its number');
        ok(length $as->name, 'and its operator');
        is($as->has('prefixes'), 0, 'and not its prefixes');

        my $domain = $client->lookup_domain('example.com');
        is($domain->domain, 'example.com', 'a domain answers itself');
        is($domain->is_registered, 1, 'and that it is registered');
        is($domain->has('dns'), 0, 'and not its records');

        my $me = $client->my_ip;
        like($me->ip, qr/[.:]/, 'my_ip answers the address this run calls from');

        ok(!grep({ $_->{carried_key} } facts()), 'no request carried a key');
    };

    subtest "a batch without a key is refused once on $name, and its bogon still answered" => sub {
        my $client = client(base_url => $base, api_key => undef, cache_size => 0);
        my $before = () = facts();

        # Two addresses on the wire: a keyless batch of one is answered as its lookup.
        my $answers = $client->lookup_batch([PROBE, '8.8.8.8', '10.0.0.1']);

        is($answers->{'10.0.0.1'}->is_bogon, 1, 'the private address was answered locally');
        for my $ip (PROBE, '8.8.8.8') {
            my $refused = $answers->{$ip};
            isa_ok($refused, 'InternetData::Error', "$ip in a batch without a key");
            is(ref $refused && $refused->kind, 'unauthorized', 'is refused as unauthorized');
            is(ref $refused && $refused->status, 401, 'with a 401');
        }
        my @sent = (facts())[$before .. scalar(facts()) - 1];
        is_deeply([map { $_->{path} } @sent], ['/batch'], 'one request, never retried');
    };
}

subtest 'a bogon is answered without touching the network' => sub {
    my $offline = InternetData->new(base_url => STAGING, ua => refusing_ua());

    my $result = $offline->lookup('10.0.0.1');

    is($result->is_bogon, 1, 'a private address is answered locally');
    is(InternetData::is_bogon('10.0.0.1'), 1, 'the exportable form agrees with the client');
    # Computed rather than served, so it carries every field whatever the plan.
    for my $flag (@InternetData::Result::FLAGS) {
        is($result->$flag, 0, "$flag is present and false on a bogon");
    }
    is_deeply($result->vpn, {}, 'a detail is present and empty');
    is_deeply($result->web, [], 'and Web IP an empty list');
    is($result->asn->{asn}, 0, 'and the AS is 0');
};

subtest 'the CI key reaches the wire, and its answer keeps the keyless one' => sub {
    my $reason = skip_reason();
    plan skip_all => $reason if $reason;

    my $keyed = client(cache_size => 0);
    my $plan = $keyed->my_entitlement->{plan};
    ok(grep({ $_->{carried_key} && $_->{path} eq '/api/v1/entitlement' } facts()),
        'the key reached the wire, so nothing below ran keyless');
    note("plan: $plan->{key}, tier $plan->{tier}");

    my ($result, $capped) = answer_or_capped('a keyed lookup', sub { $keyed->lookup(PROBE) });
    my $keyless = client(api_key => undef, cache_size => 0)->lookup(PROBE);
    my %served = map { $_ => 1 } $result->fields;
    for my $field ($keyless->fields) {
        ok($served{$field}, "the keyed answer keeps $field, which the basics serve");
    }
    # An answer to a key says whether it is whole: its organization's first lookups of the UTC day
    # are answered in full and the rest with the basics, so which half a run sees depends on how many
    # of the day's are left. Asserted by relation, never by a count.
    is($result->has('cap_reached'), 1, 'an answer to a key carries cap_reached');
    is($result->cap_reached, $capped ? 1 : 0, 'which is true exactly when the lookup raised');
    is($result->has('is_hosting'), $capped ? 0 : 1, 'is_hosting is served exactly while the answer is whole');
    is($result->has($_), $capped ? 0 : 1, "$_ is served exactly while it is whole") for qw(company abuse);
    ok(!$result->can('trial_expired'), 'and trial_expired is gone from the result');

    # A batch returns even when its entry is capped: that entry's value is the error.
    my $one = $keyed->lookup_batch([PROBE])->{+PROBE};
    ok(ref $one eq 'InternetData::Result' || (ref $one && $one->kind eq 'quota_exceeded'
        && $one->result && $one->result->cap_reached),
        'a keyed batch of one is answered, or its entry is the capped answer');

    my $before = () = facts();
    my $answers = $keyed->lookup_batch([PROBE, '8.8.8.8']);
    for my $ip (PROBE, '8.8.8.8') {
        my $answer = $answers->{$ip};
        # Batch is a paid plan's, and a free-plan key's batch of two is refused
        # as a bad request: either way, each address is answered or refused alone.
        ok(ref $answer eq 'InternetData::Result' || (ref $answer && $answer->kind eq 'bad_request'
            && $answer->status == 402) || (ref $answer && $answer->kind eq 'quota_exceeded'
            && $answer->result && $answer->result->cap_reached),
            "$ip in a keyed batch of two is answered, refused as a 402 or the capped answer");
        note("$ip: " . (ref $answer eq 'InternetData::Result' ? 'answered' : "refused: $answer"));
    }
    my @sent = (facts())[$before .. scalar(facts()) - 1];
    is_deeply([map { $_->{path} } @sent], ['/batch'], 'in one request, never retried');
    ok(!grep({ !$_->{carried_key} } @sent), 'which carried the key');
};

subtest "Googlebot's own address and user agent is a verified bot, where the answer has every field" => sub {
    my $reason = skip_reason();
    plan skip_all => $reason if $reason;
    plan skip_all => 'the installed release sends no user_agent' unless eval { InternetData->VERSION('1.20.0'); 1 };
    my $agent = 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';

    my ($result, $capped) = answer_or_capped("looking 66.249.66.1 up with Googlebot's user agent",
        sub { client(cache_size => 0)->lookup('66.249.66.1', user_agent => $agent) });

    if ($capped) {
        # An answer of the basics never carries the verdict, or is_bot.
        is($result->has('user_agent'), 0, 'an answer without every field carries no user_agent');
        return;
    }
    is($result->is_bot, 1, 'the address is a bot');
    is($result->has('user_agent'), 1, 'the answer carries user_agent');
    my $verdict = $result->user_agent // {};
    ok(exists $verdict->{$_}, "user_agent carries $_") for qw(agent kind verdict);
    is($verdict->{verdict}, 'verified', 'and its operator vouches for the address');
};

# Fails every request, so anything reaching the network is loud about it rather
# than merely slow.
sub refusing_ua {
    my $ua = Mojo::UserAgent->new;
    $ua->on(start => sub { die "the bogon path reached the network\n" });
    return $ua;
}

done_testing();
