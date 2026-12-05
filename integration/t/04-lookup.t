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

# The members a paid plan adds to an address's answer, whatever this release names: every flag
# and detail but the basics', and the objects a free key's answer leaves out. Read from the
# installed release, so a member a newer one adds is checked by it and none is named here.
my %BASICS = map { $_ => 1 } qw(is_tor is_relay is_anycast tor relay);
my @PAID_MEMBERS = (
    (grep { !$BASICS{$_} } @InternetData::Result::FLAGS, @InternetData::Result::DETAILS),
    qw(company abuse whois rwhois reverse_ip hosted_domains user_agent),
);

# The CI key's organization is on the free plan: its lookups answer the basics, and once its quota
# is spent each is refused with a 429 that carries no Retry-After, which the client raises as
# quota_exceeded, once and never retried. Every CI run shares that quota, so a test asserts by this
# relation, an answer or a spent quota, and never which one it met. Returns the answer, or undef
# where the quota was spent; anything else the call raised is fatal.
sub answer_or_spent {
    my ($what, $run) = @_;
    my $before = () = facts();
    my $result = eval { $run->() };
    return $result if $result;
    my $error = $@;
    BAIL_OUT("$what: " . (ref $error ? $error->kind . " $error" : $error))
        unless ref $error && $error->isa('InternetData::Error') && $error->kind eq 'quota_exceeded';
    is($error->retryable, 0, "$what: a spent quota is not retryable");
    is((() = facts()) - $before, 1, "$what: and was sent once");
    note("$what: the organization's quota is spent");
    return undef;
}

# What a free key's answer is, whole or not: the basics, with no member a paid plan adds.
sub is_the_basics {
    my ($what, $result) = @_;
    is($result->has('cap_reached'), 1, "$what: an answer to a key carries cap_reached");
    is($result->cap_reached, 0, "$what: false, since a spent quota is refused and never answered");
    is_deeply([grep { $result->has($_) } @PAID_MEMBERS], [], "$what: no member a paid plan adds");
}

# The keyless answers each host gave, kept so the keyed test compares against one that was already
# paid for: a keyless host answers the basics on a small budget (an address, an AS, a domain).
my %KEYLESS;

for my $env ([production => PROD], [staging => STAGING]) {
    my ($name, $base) = @$env;

    subtest "a lookup without a key answers the basics on $name" => sub {
        my $client = client(base_url => $base, api_key => undef, cache_size => 0, retries => 0);
        my $result = $KEYLESS{$name} = $client->lookup(PROBE);

        is($result->ip, PROBE, 'the wire answered about the address asked for');
        is($result->is_bogon, 0, 'and no bogon');
        for my $flag (qw(is_tor is_relay is_anycast)) {
            like($result->$flag // 'undef', qr/\A[01]\z/, "$flag is served as 0 or 1");
        }
        # A paid plan's flags: served, they read 0 or 1, and the basics may not carry them, which
        # reads as undef and never as false.
        for my $flag (grep { !$BASICS{$_} } @InternetData::Result::FLAGS) {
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
        my $client = client(base_url => $base, api_key => undef, cache_size => 0, retries => 0);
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

    my $result = answer_or_spent('a keyed lookup', sub { $keyed->lookup(PROBE) });
    if ($result) {
        my $keyless = $KEYLESS{staging};
        my %served = map { $_ => 1 } $result->fields;
        for my $field ($keyless ? $keyless->fields : ()) {
            ok($served{$field}, "the keyed answer keeps $field, which the basics serve");
        }
        is_the_basics('a keyed lookup', $result);
    }
    ok(!(InternetData::Result->can('trial_expired')), 'and trial_expired is gone from the result');

    # A batch returns even when its entry is refused: that entry's value is the error.
    my $one = $keyed->lookup_batch([PROBE])->{+PROBE};
    ok(ref $one eq 'InternetData::Result' || (ref $one && $one->kind eq 'quota_exceeded'),
        'a keyed batch of one is answered, or its entry is the spent quota');

    my $before = () = facts();
    my $answers = $keyed->lookup_batch([PROBE, '8.8.8.8']);
    for my $ip (PROBE, '8.8.8.8') {
        my $answer = $answers->{$ip};
        # Batch is a paid plan's, and a free-plan key's batch of two is refused
        # as a bad request: either way, each address is answered or refused alone.
        ok(ref $answer eq 'InternetData::Result' || (ref $answer && $answer->kind eq 'bad_request'
            && $answer->status == 402) || (ref $answer && $answer->kind eq 'quota_exceeded'),
            "$ip in a keyed batch of two is answered, refused as a 402 or the spent quota");
        note("$ip: " . (ref $answer eq 'InternetData::Result' ? 'answered' : "refused: $answer"));
    }
    my @sent = (facts())[$before .. scalar(facts()) - 1];
    is_deeply([map { $_->{path} } @sent], ['/batch'], 'in one request, never retried');
    ok(!grep({ !$_->{carried_key} } @sent), 'which carried the key');
};

# This key is on the free plan, whose answer never carries a verdict or is_bot, so what it can show
# is that sending a user agent costs the lookup nothing and the answer stays the basics. The verdict
# itself needs a paid key, which this repo has no secret for.
subtest "a lookup that sends Googlebot's user agent is answered as the basics, with no verdict" => sub {
    my $reason = skip_reason();
    plan skip_all => $reason if $reason;
    plan skip_all => 'the installed release sends no user_agent' unless eval { InternetData->VERSION('1.20.0'); 1 };
    my $agent = 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';

    my $result = answer_or_spent("looking 66.249.66.1 up with Googlebot's user agent",
        sub { client(cache_size => 0)->lookup('66.249.66.1', user_agent => $agent) });
    unless ($result) {
        note("a spent quota answers no user agent's verdict, which is all there is to read");
        return;
    }

    is($result->ip, '66.249.66.1', 'the answer is about the address asked for');
    is($result->has('user_agent'), 0, 'a free key\'s answer carries no user_agent');
    is($result->has('is_bot'), 0, 'and no is_bot');
    is_the_basics('the lookup with a user agent', $result);
};

# Fails every request, so anything reaching the network is loud about it rather
# than merely slow.
sub refusing_ua {
    my $ua = Mojo::UserAgent->new;
    $ua->on(start => sub { die "the bogon path reached the network\n" });
    return $ua;
}

done_testing();
