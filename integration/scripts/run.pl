#!/usr/bin/env perl

use strict;
use warnings;

use Cwd ();
use Digest::SHA ();
use File::Basename ();
use File::Path ();
use File::Spec ();

# Runs the integration suite against the distribution as PUBLISHED on CPAN, which
# is the one thing the offline suite cannot check: that suite tests this working
# tree, so it stays green through a tag that never landed, a MANIFEST that ships
# no lib/, or a prerequisite a consumer cannot resolve.
#
#   perl scripts/run.pl            # from integration/, with cpanm on PATH
#   ./scripts/run.sh               # the same thing in docker
#
# Two conditions make the run meaningless rather than failing, and each one skips
# with a reason instead:
#
#   1. Nothing published satisfies the floor in cpanfile. Before the first release
#      there is no artifact to test at all.
#   2. The staging key is missing. The database tests then skip from inside
#      Test::More, so the skip and its reason land in the test output rather than
#      only here. The OAuth checks carry no key and run regardless.
#
# A CPAN index that cannot be asked is neither: the run FAILS, since a skip would
# end the check of what is published without anyone hearing of it.
#
# A third makes it a FAILURE: a tarball other than the one CPAN publishes. cpanm
# resolves through whatever PERL_CPANM_OPT names, a mirror of someone's own
# included, and a module loaded from local/ proves only that cpanm installed it,
# so the tarball it installed is held to the sha256 CPAN's CHECKSUMS lists.

my $MODULE = 'InternetData';
my $SECRET = 'INTERNETDATA_STAGING_KEY';
# Where that CHECKSUMS is read: cpanm's own default mirror, unless a rehearsal
# against a stand-in for CPAN names another.
my $CPAN = $ENV{CPAN_MIRROR} || 'https://www.cpan.org';
# The index asked whether a distribution exists at all.
my $INDEX = $ENV{CPAN_INDEX} || 'https://cpanmetadb.plackperl.org';
my $ROOT = Cwd::abs_path(File::Spec->catdir(File::Basename::dirname(__FILE__), '..'));
my $LOCAL_LIB = File::Spec->catdir($ROOT, 'local');
my $INSTALLED_LIB = File::Spec->catdir($LOCAL_LIB, 'lib', 'perl5');
my $DISTS = File::Spec->catdir($LOCAL_LIB, 'dists');

main();

sub main {
    chdir $ROOT or fail("cannot enter $ROOT: $!");
    my $floor = required_version();

    my $published = published_version($floor);
    return unless defined $published;
    print "==> $MODULE $published is published, and cpanfile asks for $floor or newer\n";
    report_key();

    # Removed first, so every run resolves the floor afresh against CPAN. A kept
    # tree would pin whatever the first run happened to pick, and the daily run
    # would stop noticing new releases.
    File::Path::rmtree($LOCAL_LIB) if -d $LOCAL_LIB;
    run(cpanm(), '--notest', '--quiet', "--local-lib=$LOCAL_LIB", "--save-dists=$DISTS", "$MODULE~>=$floor")
        or fail("cpanm could not install $MODULE~>=$floor");
    my $version = assert_installed($floor);
    assert_published_tarball($version);

    # Overwritten rather than extended: an inherited PERL5LIB naming the working
    # tree beside this directory would put the unreleased code back in @INC, and
    # every test would pass against it.
    $ENV{PERL5LIB} = $INSTALLED_LIB;
    run('prove', '-It/lib', '-r', 't') or exit 1;
}

# The floor is declared once, in cpanfile, and read from there rather than
# repeated here: two copies of a version number drift.
sub required_version {
    open my $fh, '<', File::Spec->catfile($ROOT, 'cpanfile')
        or fail("cannot read cpanfile: $!");
    while (my $line = <$fh>) {
        return $1 if $line =~ /^\s*requires\s+'\Q$MODULE\E'\s*,\s*'([^']+)'/;
    }
    fail("cpanfile does not require $MODULE");
}

# What CPAN would actually resolve, asked with cpanm's own resolver so the answer
# is what an install will see. The index is asked first whether the distribution
# exists, which it answers 404 before the first release: `cpanm --info` exits 1
# alike for that and for an index it could not reach.
#
# The version has to be compared HERE. `cpanm --info Foo~>=99` answers with the
# newest release and exits 0 even when nothing satisfies the range, so trusting
# its exit status would report an ancient release as a match, and only the
# install two steps later would notice.
sub published_version {
    my ($floor) = @_;
    my $url = "$INDEX/v1.0/package/$MODULE";
    my ($asked, $answer) = capture(
        'curl', '-sS', '--max-time', '60', '--retry', '3', '-o', '/dev/null', '-w', '%{http_code}', $url,
    );
    # The status is the last thing curl prints: a failed attempt it retried is reported ahead of it.
    my ($status) = $answer =~ /([0-9]{3})\z/;
    fail("cannot ask $url\n$answer") unless $asked && defined $status && $status =~ /\A(?:200|404)\z/;
    if ($status eq '404') {
        skip("$MODULE is not on CPAN, so there is no published distribution to test");
        return undef;
    }
    my ($ok, $out) = capture(cpanm(), '--info', $MODULE);
    fail("cpanm could not resolve $MODULE, which $url lists\n$out") unless $ok;
    my ($version) = $out =~ /\Q$MODULE\E-([0-9][0-9._]*)\.(?:tar\.gz|tgz|zip)/;
    fail("cpanm resolved $MODULE to '$out', which names no version") unless defined $version;
    if (!newer_or_same($version, $floor)) {
        skip("the newest published $MODULE is $version, and cpanfile asks for $floor or newer");
        return undef;
    }
    return $version;
}

# cpanm can exit 0 having installed NOTHING, and Makefile.PL only WARNS about a
# prerequisite it cannot satisfy, so the install is believed only once a probe
# process has LOADED the module and said where from. Without this the run fails
# several steps later inside the suite, with a message that reads like a code
# fault rather than a resolution one.
sub assert_installed {
    my ($floor) = @_;
    my $probe = <<'PROBE';
        print "$InternetData::VERSION\n$INC{'InternetData.pm'}\n";
PROBE
    local $ENV{PERL5LIB} = $INSTALLED_LIB;
    my ($ok, $out) = capture($^X, "-I$INSTALLED_LIB", "-M$MODULE", '-e', $probe);
    fail("$MODULE did not install: it cannot be loaded from $INSTALLED_LIB\n$out") unless $ok;

    my ($version, $loaded) = split /\n/, $out;
    fail("$MODULE installed but reports no version") unless defined $version && length $version;
    fail("installed $MODULE $version, and cpanfile asks for $floor or newer")
        unless newer_or_same($version, $floor);

    # The suite is worthless if the toolchain handed it the working tree, and
    # that failure is silent: every test passes, against code that was never
    # released.
    my $resolved = Cwd::abs_path($loaded) || $loaded;
    my $installed = Cwd::abs_path($INSTALLED_LIB) || $INSTALLED_LIB;
    fail("$MODULE was loaded from $resolved, which is not the installed copy under $installed")
        unless index($resolved, "$installed/") == 0;
    print "==> testing $MODULE $version from $resolved\n";
    return $version;
}

# The tarball cpanm installed, held to the sha256 CPAN's CHECKSUMS lists for that
# file. Read cache-busted: the CDN in front of CPAN holds a listing for minutes,
# and a release this run is the first to see would be missing from it. Retried
# for two minutes: that CDN answered 503 for at least 85 s after an upload
# (2026-10-20, 07:27:55 to 07:29:20 UTC).
sub assert_published_tarball {
    my ($version) = @_;
    my $file = "$MODULE-$version.tar.gz";
    my @saved = glob(File::Spec->catfile($DISTS, 'authors', 'id', '*', '*', '*', $file));
    fail("cpanm kept no $file under $DISTS, so what it installed cannot be checked")
        unless @saved == 1;
    my ($author) = $saved[0] =~ m{/authors/id/(.+)/[^/]+\z};

    my $url = "$CPAN/authors/id/$author/CHECKSUMS?t=" . time;
    my ($ok, $checksums) = capture('curl', '-fsS', '--retry', '8', '--retry-delay', '15', $url);
    fail("cannot read $url\n$checksums") unless $ok;
    my ($entry) = $checksums =~ /'\Q$file\E'\s*=>\s*\{([^}]*)\}/;
    my ($want) = defined $entry ? $entry =~ /'sha256'\s*=>\s*'([0-9a-f]{64})'/ : ();
    fail("$CPAN lists no sha256 for $file, so nothing says it published what cpanm installed")
        unless $want;

    my $have = Digest::SHA->new(256)->addfile($saved[0], 'b')->hexdigest;
    fail("the $file cpanm installed has sha256 $have where $CPAN publishes $want, "
        . 'so something other than CPAN served it') unless $have eq $want;
    print "==> $file is the tarball $CPAN publishes, sha256 $have\n";
}

# Names only, never values: these logs are public. Blank counts as absent, since
# CI interpolates a secret that does not exist to an empty string, and the client
# sends no credential for one.
sub report_key {
    if (($ENV{$SECRET} // '') !~ /\S/) {
        print "==> no staging key: the database tests will skip\n";
        notice("$SECRET is not set, so every database assertion is skipped");
        return;
    }
    print "==> staging key present\n";
}

sub cpanm {
    return $ENV{CPANM} || 'cpanm';
}

sub newer_or_same {
    my ($have, $want) = @_;
    my @have = split /[._]/, $have;
    my @want = split /[._]/, $want;
    for my $i (0 .. 2) {
        my $left = $have[$i] || 0;
        my $right = $want[$i] || 0;
        return 1 if $left > $right;
        return 0 if $left < $right;
    }
    return 1;
}

sub run {
    my @command = @_;
    print '==> ' . join(' ', @command) . "\n";
    return system(@command) == 0;
}

sub capture {
    my @command = @_;
    my $pid = open my $fh, '-|';
    fail("cannot fork: $!") unless defined $pid;
    if (!$pid) {
        open STDERR, '>&', \*STDOUT;
        exec @command or exit 127;
    }
    my $out = do { local $/; <$fh> };
    close $fh;
    $out = '' unless defined $out;
    $out =~ s/\s+\z//;
    return ($? == 0, $out);
}

# Exit 0: a skip means the run could say nothing, not that something is wrong.
sub skip {
    my ($reason) = @_;
    print "==> SKIPPED: $reason\n";
    notice("Integration suite skipped: $reason");
    exit 0;
}

sub fail {
    my ($reason) = @_;
    print STDERR "==> FAILED: $reason\n";
    exit 1;
}

# Surfaced on the workflow run itself, so a skip is visible without opening the
# log and reading to the end of it.
sub notice {
    my ($message) = @_;
    return unless ($ENV{GITHUB_ACTIONS} || '') eq 'true';
    print "::notice title=Integration::$message\n";
}
