#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-only
# Inside hosted macOS (root LaunchDaemon): silent pull-based hot-updater for
# xnulinux guest plugins, libraries, and helper scripts.

use strict;
use warnings;
use Digest::SHA ();
use File::Basename qw(dirname);
use File::Path qw(make_path);
use Getopt::Long qw(GetOptions);
use JSON::PP qw(decode_json encode_json);

my $URL          = 'http://192.168.77.1:5990';
my $INTERVAL     = 30;
my $ONCE         = 0;
my $ROOT         = '/';
my $VERSION_FILE = '';
my $HELP         = 0;

my @ALLOWED_PREFIXES = (
    '/Library/GPUBundles/',
    '/Library/Audio/Plug-Ins/HAL/',
    '/Library/Video/Plug-Ins/',
    '/usr/local/lib/',
    '/usr/local/bin/',
    '/Library/LaunchAgents/',
    '/Library/LaunchDaemons/',
);

GetOptions(
    'url=s'          => \$URL,
    'interval=i'     => \$INTERVAL,
    'once'           => \$ONCE,
    'root=s'         => \$ROOT,
    'version-file=s' => \$VERSION_FILE,
    'help|h'         => \$HELP,
) or die "Usage: $0 [--url URL] [--interval SECS] [--once] [--root DIR] [--version-file FILE]\n";

if ($HELP) {
    print "Usage: $0 [--url URL] [--interval SECS] [--once] [--root DIR] [--version-file FILE]\n";
    exit 0;
}

$URL  =~ s{/+$}{};
$ROOT =~ s{/+$}{};
$ROOT = '' if $ROOT eq '';
$VERSION_FILE = ($ROOT ? "$ROOT/var/db/xnulinux-guest-payload.version" : '/var/db/xnulinux-guest-payload.version')
    unless $VERSION_FILE;

sub log_msg {
    my ($msg) = @_;
    print STDERR "[xnu-guest-agent] $msg\n";
}

sub is_target_allowed {
    my ($target) = @_;
    return 0 unless defined $target && $target =~ m{^/};
    return 0 if $target =~ /\x00/;
    my @parts = split m{/+}, $target;
    for my $p (@parts) {
        return 0 if $p eq '..' || $p eq '.';
    }
    for my $pfx (@ALLOWED_PREFIXES) {
        return 1 if index($target, $pfx) == 0 && length($target) > length($pfx);
    }
    return 0;
}

sub is_src_safe {
    my ($src) = @_;
    return 0 unless defined $src && length($src) > 0;
    return 0 if $src =~ m{^/} || $src =~ /\x00/;
    my @parts = split m{/+}, $src;
    for my $p (@parts) {
        return 0 if $p eq '' || $p eq '.' || $p eq '..';
    }
    return 1;
}

sub host_path {
    my ($target) = @_;
    return ($ROOT ? "$ROOT$target" : $target);
}

sub sha256_file {
    my ($path) = @_;
    return '' unless -f $path;
    my $sha = Digest::SHA->new(256);
    eval { $sha->addfile($path, 'b'); };
    return '' if $@;
    return lc($sha->hexdigest);
}

sub http_get_to_file {
    my ($url, $dest) = @_;
    my $rc = system('curl', '-fsSL', '--connect-timeout', '5', '--max-time', '120', '-o', $dest, $url);
    return $rc == 0;
}

sub http_get_body {
    my ($url) = @_;
    open(my $fh, '-|', 'curl', '-fsSL', '--connect-timeout', '5', '--max-time', '30', $url) or return undef;
    local $/;
    my $body = <$fh>;
    close($fh);
    return ($? == 0) ? $body : undef;
}

sub post_report {
    my ($payload) = @_;
    my $json = encode_json($payload);
    my $tmp  = "$VERSION_FILE.report.$$";
    eval { make_path(dirname($tmp)); };
    if (open(my $fh, '>', $tmp)) {
        print {$fh} $json;
        close($fh);
        system(
            'curl', '-fsS', '--connect-timeout', '5', '--max-time', '15',
            '-H', 'Content-Type: application/json',
            '-X', 'POST', '--data-binary', '@' . $tmp,
            "$URL/report"
        );
        unlink($tmp);
    }
}

sub read_current_version {
    return '' unless -r $VERSION_FILE;
    open(my $fh, '<', $VERSION_FILE) or return '';
    my $v = <$fh>;
    close($fh);
    chomp($v) if defined $v;
    return $v // '';
}

sub write_current_version {
    my ($ver) = @_;
    make_path(dirname($VERSION_FILE));
    my $tmp = "$VERSION_FILE.tmp.$$";
    open(my $fh, '>', $tmp) or die "cannot write $tmp: $!";
    print {$fh} "$ver\n";
    close($fh);
    rename($tmp, $VERSION_FILE) or die "cannot rename $tmp -> $VERSION_FILE: $!";
}

sub apply_metadata {
    my ($path, $mode_str, $owner_str) = @_;
    if (defined $mode_str && $mode_str =~ /^0?[0-7]{3,4}$/) {
        chmod(oct($mode_str), $path) or die "chmod $mode_str $path failed: $!";
    }
    if ($< == 0 && defined $owner_str && $owner_str =~ /^([A-Za-z0-9_.-]+):([A-Za-z0-9_.-]+)$/) {
        my ($user, $group) = ($1, $2);
        my $uid = ($user =~ /^\d+$/) ? int($user) : getpwnam($user);
        my $gid = ($group =~ /^\d+$/) ? int($group) : getgrnam($group);
        if (defined $uid && defined $gid) {
            chown($uid, $gid, $path) or die "chown $owner_str $path failed: $!";
        }
    }
}

sub run_action {
    my ($action) = @_;
    if ($action eq 'clip-restart') {
        my $clip_inst = host_path('/usr/local/bin/install-clip-guest.sh');
        if (-x $clip_inst) {
            system($clip_inst, 'install');
        }
    } elsif ($action eq 'audio-restart') {
        if ($ROOT eq '') {
            system('killall', 'coreaudiod');
        }
    }
}

sub sync_once {
    my $raw = http_get_body("$URL/manifest.json");
    unless (defined $raw && length($raw) > 0) {
        return 0;
    }

    my $manifest = eval { decode_json($raw) };
    if ($@ || ref($manifest) ne 'HASH' || !defined $manifest->{version} || ref($manifest->{files}) ne 'ARRAY') {
        log_msg("invalid manifest from $URL");
        post_report({ status => 'error', version => read_current_version(), error => 'invalid manifest' });
        return 1;
    }

    my $target_ver = "$manifest->{version}";
    my $cur_ver    = read_current_version();
    my @entries    = @{ $manifest->{files} };

    my @pending;
    for my $e (@entries) {
        next unless ref($e) eq 'HASH';
        my $src    = $e->{src}    // '';
        my $target = $e->{target} // '';
        my $sha    = lc($e->{sha256} // '');
        if (!is_src_safe($src) || !is_target_allowed($target) || $sha !~ /^[0-9a-f]{64}$/) {
            log_msg("manifest validation failed for target=$target src=$src");
            post_report({
                status         => 'error',
                version        => $cur_ver,
                target_version => $target_ver,
                error          => "disallowed target or invalid manifest entry: $target",
            });
            return 1;
        }
        my $dest = host_path($target);
        my $cur_sha = sha256_file($dest);
        if ($cur_sha ne $sha) {
            push @pending, { entry => $e, dest => $dest, sha => $sha, src => $src };
        }
    }

    if (!@pending) {
        if ($cur_ver ne $target_ver) {
            eval { write_current_version($target_ver); };
        }
        post_report({
            status         => 'up-to-date',
            version        => $target_ver,
            target_version => $target_ver,
            updated        => 0,
        });
        return 0;
    }

    # Phase 1: Stage all changed files to <dest>.xnu-new and verify SHA-256 before touching any live file.
    my @staged;
    my $stage_err = '';
    for my $item (@pending) {
        my $dest = $item->{dest};
        my $newp = "$dest.xnu-new";
        eval { make_path(dirname($dest)); };
        if ($@) {
            $stage_err = "mkdir failed for $dest: $@";
            last;
        }
        unlink($newp);
        my $furl = "$URL/files/$item->{src}";
        if (!http_get_to_file($furl, $newp)) {
            $stage_err = "download failed for $item->{src}";
            last;
        }
        my $got_sha = sha256_file($newp);
        if ($got_sha ne $item->{sha}) {
            $stage_err = "sha256 mismatch for $item->{src}: expected $item->{sha}, got $got_sha";
            last;
        }
        eval { apply_metadata($newp, $item->{entry}{mode}, $item->{entry}{owner}); };
        if ($@) {
            $stage_err = "metadata failed for $newp: $@";
            last;
        }
        push @staged, { %$item, newp => $newp, bakp => "$dest.xnu-bak" };
    }

    if ($stage_err ne '') {
        for my $item (@pending) {
            unlink("$item->{dest}.xnu-new");
        }
        log_msg("staging aborted: $stage_err");
        post_report({
            status         => 'error',
            version        => $cur_ver,
            target_version => $target_ver,
            error          => $stage_err,
        });
        return 1;
    }

    # Phase 2: Atomic swap with full rollback on error.
    my @swapped;
    my $swap_err = '';
    for my $item (@staged) {
        my ($dest, $newp, $bakp) = ($item->{dest}, $item->{newp}, $item->{bakp});
        unlink($bakp);
        my $had_orig = -e $dest ? 1 : 0;
        if ($had_orig) {
            if (!rename($dest, $bakp)) {
                $swap_err = "backup rename failed for $dest: $!";
                last;
            }
        }
        if (!rename($newp, $dest)) {
            $swap_err = "activate rename failed for $dest: $!";
            rename($bakp, $dest) if $had_orig && -e $bakp;
            last;
        }
        push @swapped, { dest => $dest, bakp => $bakp, had_orig => $had_orig };
    }

    if ($swap_err ne '') {
        for my $s (reverse @swapped) {
            if ($s->{had_orig} && -e $s->{bakp}) {
                rename($s->{bakp}, $s->{dest});
            } elsif (!$s->{had_orig}) {
                unlink($s->{dest});
            }
        }
        for my $item (@staged) {
            unlink($item->{newp});
            unlink($item->{bakp});
        }
        log_msg("swap failed and rolled back: $swap_err");
        post_report({
            status         => 'error',
            version        => $cur_ver,
            target_version => $target_ver,
            error          => $swap_err,
        });
        return 1;
    }

    for my $s (@swapped) {
        unlink($s->{bakp}) if $s->{had_orig};
    }

    if ($ROOT eq '' && -x '/usr/bin/codesign') {
        my %bundles;
        for my $item (@staged) {
            my $dest = $item->{dest};
            if ($dest =~ m{\.(?:dylib|so)$} || $dest =~ m{/Contents/MacOS/}) {
                system('/usr/bin/codesign', '-s', '-', '--force', $dest);
            }
            if ($dest =~ m{^(/Library/(?:GPUBundles|Audio/Plug-Ins/HAL|Video/Plug-Ins)/[^/]+\.(?:bundle|driver))/}) {
                $bundles{$1} = 1;
            }
        }
        for my $b (sort keys %bundles) {
            system('/usr/bin/codesign', '-s', '-', '--force', $b) if -d $b;
        }
    }

    eval { write_current_version($target_ver); };

    my %actions;
    for my $item (@staged) {
        my $act = $item->{entry}{action} // 'none';
        $actions{$act} = 1;
    }

    my $final_status = 'updated';
    if ($actions{'reboot-required'}) {
        $final_status = 'reboot-required';
    } else {
        run_action('clip-restart')  if $actions{'clip-restart'};
        run_action('audio-restart') if $actions{'audio-restart'};
    }

    log_msg("updated " . scalar(@staged) . " file(s) to version $target_ver (status=$final_status)");
    post_report({
        status         => $final_status,
        version        => $target_ver,
        target_version => $target_ver,
        updated        => scalar(@staged),
    });
    return 0;
}

if ($ONCE) {
    exit sync_once();
}

while (1) {
    sync_once();
    sleep($INTERVAL);
}
