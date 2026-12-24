#!/bin/bash

# Runs the suite inside the official perl image, so the box needs no Perl
# toolchain and every run starts from the same one.
#
#   ./scripts/test.sh                          # the whole suite
#   PERL_IMAGE=perl:5.22 ./scripts/test.sh     # the floor, and the oldest image
#                                              # current docker can still pull
#   NEWEST=1 ./scripts/test.sh                 # on the newest dependencies, as CI's
#   INTERNETDATA_LIVE=1 ./scripts/test.sh t/07-live.t
#   ./scripts/test.sh t/02-client.t            # one file
#
# The tree is mounted READ ONLY and copied in, so a build can never leave blib/,
# a Makefile or a root-owned file behind. Dependencies are Makefile.PL's, in a
# named docker volume per image, so only the first run pays for them and a raised
# floor holds there too. NEWEST=1 takes each dependency's newest release, which a
# fresh install gets, into a volume of its own.

set -euo pipefail

cd "$(dirname "$0")/.."

PERL_IMAGE="${PERL_IMAGE:-perl:5.40}"
DEPS_VOLUME="internetdata-perl-deps-$(echo "$PERL_IMAGE" | tr ':/' '__')"
DEPS="--installdeps ."
if [ -n "${NEWEST:-}" ] ; then
    DEPS_VOLUME="${DEPS_VOLUME}-newest"
    DEPS="Mojolicious IO::Socket::SSL Net::SSLeay"
fi
TESTS="${*:-t}"

docker run --rm \
    -v "$PWD:/src:ro" \
    -v "$DEPS_VOLUME:/deps" \
    -e "PERL5LIB=/deps/lib/perl5" \
    -e INTERNETDATA_LIVE \
    -e INTERNETDATA_API_KEY \
    "$PERL_IMAGE" sh -euc "
        cp -R /src /w
        cd /w
        cpanm --notest --quiet --local-lib=/deps ${DEPS}
        perl Makefile.PL
        make
        prove -Ilib -Iblib/lib -r ${TESTS}
    "
