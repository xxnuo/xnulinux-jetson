#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-only
# Zero-dependency macOS guest clipboard daemon for xnu-clip-sync.py.
# Syncs NSPasteboard (UTF-8 text and PNG images) over TCP port 5989 with
# 192.168.77.1 using built-in macOS Perl 5.34 + persistent JXA AppKit helper.
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use IO::Socket::INET;
use IO::Select;
use Socket qw(IPPROTO_TCP TCP_NODELAY SOL_SOCKET SO_KEEPALIVE);
use JSON::PP ();
use MIME::Base64 qw(encode_base64 decode_base64);
use Time::HiRes qw(time sleep);
use IPC::Open2 qw(open2);
use Digest::SHA qw(sha256_hex);
use POSIX qw(:sys_wait_h);

my $DEFAULT_HOST = $ENV{XNU_CLIP_HOST} // '192.168.77.1';
my $DEFAULT_PORT = $ENV{XNU_CLIP_PORT} // 5989;
my $DEFAULT_TOKEN = $ENV{XNU_CLIP_TOKEN} // '';
my $MAX_PAYLOAD = 16 * 1024 * 1024;
my $PING_INTERVAL_S = 10.0;
my $PEER_TIMEOUT_S = 30.0;
my $HELPER_MAX_POLLS = 50000;
my $HELPER_MAX_XFER = 1000;

my $host = $DEFAULT_HOST;
my $port = $DEFAULT_PORT;
my $token = $DEFAULT_TOKEN;
my $interval = 0.15;
my $idle_interval = 0.40;
my $max_bytes = $MAX_PAYLOAD;

GetOptions(
    'connect=s'       => \$host,
    'port=i'          => \$port,
    'token=s'         => \$token,
    'interval=f'      => \$interval,
    'idle-interval=f' => \$idle_interval,
    'max-bytes=i'     => \$max_bytes,
) or die "Usage: $0 [--connect HOST] [--port PORT] [--token TOKEN] [--interval S] [--idle-interval S] [--max-bytes N]\n";

my $STOP = 0;
$SIG{INT}  = sub { $STOP = 1; };
$SIG{TERM} = sub { $STOP = 1; };
$SIG{PIPE} = 'IGNORE';

my $JSON = JSON::PP->new->utf8(1);

my $JXA_SCRIPT = <<'JXA';
ObjC.import("AppKit");
ObjC.import("Foundation");

const pb = $.NSPasteboard.generalPasteboard;
const stdin = $.NSFileHandle.fileHandleWithStandardInput;
const stdout = $.NSFileHandle.fileHandleWithStandardOutput;
const maxBytes = parseInt($.NSProcessInfo.processInfo.environment.objectForKey("XNU_CLIP_MAX_BYTES") ? ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("XNU_CLIP_MAX_BYTES")) : "16777216", 10) || 16777216;
let lastCC = -1;

function writeLine(s) {
  const data = $.NSString.stringWithString(s + "\n").dataUsingEncoding($.NSUTF8StringEncoding);
  stdout.writeData(data);
}

function isNilObj(o) {
  if (!o) return true;
  if (typeof o.isNil === "function" && o.isNil()) return true;
  const u = ObjC.unwrap(o);
  return u === undefined || u === null;
}

function listTypes() {
  const arr = pb.types;
  const out = [];
  if (isNilObj(arr)) return out;
  const n = Number(arr.count);
  for (let i = 0; i < n; i++) {
    const t = ObjC.unwrap(arr.objectAtIndex(i));
    if (t) out.push(t);
  }
  return out;
}

function handlePoll() {
  const cc = Number(pb.changeCount);
  if (cc === lastCC) {
    writeLine("U");
    return;
  }
  lastCC = cc;
  const types = listTypes();
  if (types.length === 0) {
    writeLine("E");
    return;
  }
  const hasFileUrl = types.indexOf("public.file-url") >= 0;
  const hasPng = types.indexOf("public.png") >= 0;
  const hasTiff = types.indexOf("public.tiff") >= 0;
  const hasRich = types.indexOf("public.html") >= 0 || types.indexOf("public.rtf") >= 0;
  const hasStr = types.indexOf("public.utf8-plain-text") >= 0 || types.indexOf("NSStringPboardType") >= 0;

  if (!hasFileUrl && hasPng && !hasRich) {
    const png = pb.dataForType($.NSPasteboardTypePNG);
    if (!isNilObj(png)) {
      if (Number(png.length) > maxBytes) { writeLine("O"); return; }
      const b64 = ObjC.unwrap(png.base64EncodedStringWithOptions(0));
      if (b64) { writeLine("B image/png " + b64); return; }
    }
  }

  if (hasStr) {
    const s = pb.stringForType($.NSPasteboardTypeString);
    if (!isNilObj(s)) {
      const data = s.dataUsingEncoding($.NSUTF8StringEncoding);
      if (!isNilObj(data)) {
        if (Number(data.length) > maxBytes) { writeLine("O"); return; }
        const b64 = ObjC.unwrap(data.base64EncodedStringWithOptions(0));
        writeLine("T " + (b64 || ""));
        return;
      }
    }
  }

  if (!hasFileUrl && (hasPng || hasTiff)) {
    let png = hasPng ? pb.dataForType($.NSPasteboardTypePNG) : null;
    if (isNilObj(png) && hasTiff) {
      const tiff = pb.dataForType($.NSPasteboardTypeTIFF);
      if (!isNilObj(tiff)) {
        const rep = $.NSBitmapImageRep.imageRepWithData(tiff);
        if (!isNilObj(rep)) {
          png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
        }
      }
    }
    if (!isNilObj(png)) {
      if (Number(png.length) > maxBytes) { writeLine("O"); return; }
      const b64 = ObjC.unwrap(png.base64EncodedStringWithOptions(0));
      if (b64) { writeLine("B image/png " + b64); return; }
    }
  }

  writeLine("E");
}

function handleSetText(b64) {
  const data = b64.length > 0
    ? $.NSData.alloc.initWithBase64EncodedStringOptions(b64, 0)
    : $.NSData.data;
  if (isNilObj(data)) { writeLine("ERR bad_b64"); return; }
  const s = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
  if (isNilObj(s)) { writeLine("ERR bad_utf8"); return; }
  pb.clearContents;
  pb.setStringForType(s, $.NSPasteboardTypeString);
  lastCC = Number(pb.changeCount);
  writeLine("OK");
}

function handleSetBin(mime, b64) {
  if (mime !== "image/png") { writeLine("ERR unsupported_mime"); return; }
  const data = $.NSData.alloc.initWithBase64EncodedStringOptions(b64, 0);
  if (isNilObj(data)) { writeLine("ERR bad_b64"); return; }
  pb.clearContents;
  pb.setDataForType(data, $.NSPasteboardTypePNG);
  lastCC = Number(pb.changeCount);
  writeLine("OK");
}

function dispatch(line) {
  if (!line) return true;
  if (line === "QUIT") return false;
  if (line === "POLL") {
    handlePoll();
    return true;
  }
  if (line.indexOf("SET_TEXT ") === 0) {
    handleSetText(line.slice(9));
    return true;
  }
  if (line === "SET_TEXT") {
    handleSetText("");
    return true;
  }
  if (line.indexOf("SET_BIN ") === 0) {
    const rest = line.slice(8);
    const sp = rest.indexOf(" ");
    if (sp > 0) handleSetBin(rest.slice(0, sp), rest.slice(sp + 1));
    else writeLine("ERR bad_cmd");
    return true;
  }
  writeLine("ERR unknown");
  return true;
}

const chunks = [];
let running = true;
while (running) {
  const data = stdin.availableData;
  if (isNilObj(data) || Number(data.length) === 0) break;
  const s = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding));
  if (!s) continue;
  let start = 0;
  while (true) {
    const nl = s.indexOf("\n", start);
    if (nl < 0) {
      if (start < s.length) chunks.push(s.slice(start));
      break;
    }
    chunks.push(s.slice(start, nl));
    const line = chunks.join("").replace(/\r$/, "");
    chunks.length = 0;
    if (!dispatch(line)) { running = false; break; }
    start = nl + 1;
  }
}
JXA

my ($h_out, $h_in, $h_pid);
my $h_polls = 0;
my $h_xfers = 0;
my $use_fallback_pb = 0;

sub stop_helper {
    if (defined $h_pid) {
        if (defined $h_in) {
            eval { print {$h_in} "QUIT\n"; close($h_in); };
        }
        eval { close($h_out) if defined $h_out; };
        my $waited = 0;
        while ($waited < 10) {
            my $r = waitpid($h_pid, WNOHANG);
            last if $r > 0 || $r == -1;
            sleep(0.02);
            $waited++;
        }
        if (waitpid($h_pid, WNOHANG) == 0) {
            kill('TERM', $h_pid);
            waitpid($h_pid, 0);
        }
    }
    $h_out = $h_in = $h_pid = undef;
    $h_polls = 0;
    $h_xfers = 0;
}

sub start_helper {
    stop_helper();
    local $ENV{XNU_CLIP_MAX_BYTES} = "$max_bytes";
    if (defined $ENV{XNU_CLIP_HELPER} && length $ENV{XNU_CLIP_HELPER}) {
        $h_pid = open2($h_out, $h_in, $ENV{XNU_CLIP_HELPER});
    } elsif (-x '/usr/bin/osascript') {
        $h_pid = open2($h_out, $h_in, '/usr/bin/osascript', '-l', 'JavaScript', '-e', $JXA_SCRIPT);
    } else {
        $use_fallback_pb = 1;
        return;
    }
    binmode($h_in);
    binmode($h_out);
    my $old = select($h_in); $| = 1; select($old);
}

sub helper_cmd {
    my ($cmd, $is_xfer) = @_;
    return undef if $use_fallback_pb;
    if (!defined $h_pid || $h_polls >= $HELPER_MAX_POLLS || $h_xfers >= $HELPER_MAX_XFER) {
        start_helper();
        return undef if $use_fallback_pb;
    }
    my $ok = eval { print {$h_in} "$cmd\n" };
    if (!$ok) {
        start_helper();
        return undef if $use_fallback_pb;
        print {$h_in} "$cmd\n" or return undef;
    }
    my $resp = <$h_out>;
    if (!defined $resp) {
        start_helper();
        return undef if $use_fallback_pb;
        print {$h_in} "$cmd\n" or return undef;
        $resp = <$h_out>;
        return undef unless defined $resp;
    }
    $resp =~ s/[\r\n]+$//;
    $h_polls++;
    $h_xfers++ if $is_xfer;
    return $resp;
}

sub fallback_read_text {
    open(my $fh, '-|', '/usr/bin/pbpaste') or return undef;
    binmode($fh);
    local $/;
    my $raw = <$fh>;
    close($fh);
    return undef unless $? == 0 && defined $raw;
    return ['oversized', 'pbpaste:' . length($raw)] if length($raw) > $max_bytes;
    return undef if index($raw, "\0") >= 0;
    return ['text', $raw];
}

sub fallback_write_text {
    my ($raw) = @_;
    open(my $fh, '|-', '/usr/bin/pbcopy') or return;
    binmode($fh);
    print {$fh} $raw;
    close($fh);
}

sub read_local_clipboard {
    if ($use_fallback_pb) {
        return fallback_read_text();
    }
    my $resp = helper_cmd('POLL', 0);
    if (!defined $resp) {
        return $use_fallback_pb ? fallback_read_text() : undef;
    }
    return ['unchanged'] if $resp eq 'U';
    return ['empty']     if $resp eq 'E';
    return ['oversized', 'jxa'] if $resp eq 'O';
    if ($resp =~ /^T (.*)$/s) {
        my $raw = decode_base64($1);
        return ['oversized', 'text:' . length($raw)] if length($raw) > $max_bytes;
        return ['empty'] if index($raw, "\0") >= 0;
        $h_xfers++;
        return ['text', $raw];
    }
    if ($resp =~ /^B (\S+) (.+)$/s) {
        my ($mime, $b64) = ($1, $2);
        my $raw = decode_base64($b64);
        return ['oversized', 'bin:' . length($raw)] if length($raw) > $max_bytes;
        $h_xfers++;
        return ['bin', $mime, $raw];
    }
    return undef;
}

sub write_local_text {
    my ($raw_utf8) = @_;
    if ($use_fallback_pb) {
        fallback_write_text($raw_utf8);
        return;
    }
    my $b64 = encode_base64($raw_utf8, '');
    my $resp = helper_cmd("SET_TEXT $b64", 1);
    if (!defined $resp && $use_fallback_pb) {
        fallback_write_text($raw_utf8);
    }
}

sub write_local_bin {
    my ($mime, $raw_bin) = @_;
    return if $use_fallback_pb;
    my $b64 = encode_base64($raw_bin, '');
    helper_cmd("SET_BIN $mime $b64", 1);
}

sub send_frame {
    my ($sock, $obj) = @_;
    my $payload = $JSON->encode($obj);
    die "clipboard payload exceeds limit\n" if length($payload) > $max_bytes;
    my $frame = pack('N', length($payload)) . $payload;
    my $off = 0;
    my $len = length($frame);
    while ($off < $len) {
        my $w = syswrite($sock, $frame, $len - $off, $off);
        die "socket write failed: $!\n" unless defined $w && $w > 0;
        $off += $w;
    }
}

sub recv_exact_blocking {
    my ($sock, $n) = @_;
    my $buf = '';
    while (length($buf) < $n) {
        my $r = sysread($sock, my $chunk, $n - length($buf));
        return undef unless defined $r && $r > 0;
        $buf .= $chunk;
    }
    return $buf;
}

sub recv_frame_blocking {
    my ($sock) = @_;
    my $hdr = recv_exact_blocking($sock, 4);
    return undef unless defined $hdr;
    my ($n) = unpack('N', $hdr);
    die "invalid frame length: $n\n" if $n == 0 || $n > $max_bytes;
    my $body = recv_exact_blocking($sock, $n);
    return undef unless defined $body;
    return $JSON->decode($body);
}

sub item_key {
    my ($item) = @_;
    return undef unless defined $item;
    if ($item->[0] eq 'text') {
        return 'T:' . sha256_hex($item->[1]);
    }
    if ($item->[0] eq 'bin') {
        return 'B:' . $item->[1] . ':' . sha256_hex($item->[2]);
    }
    return undef;
}

sub send_clip_item {
    my ($sock, $item) = @_;
    if ($item->[0] eq 'text') {
        my $txt = $item->[1];
        return ['oversized', 'enc:' . length($txt)] if length($txt) > $max_bytes - 64;
        utf8::decode($txt);
        send_frame($sock, { type => 'clip', text => $txt });
        return ['sent', item_key($item)];
    }
    if ($item->[0] eq 'bin') {
        my ($mime, $raw) = ($item->[1], $item->[2]);
        my $b64 = encode_base64($raw, '');
        return ['oversized', 'encbin:' . length($raw)] if length($b64) + length($mime) + 64 > $max_bytes;
        send_frame($sock, { type => 'clip_bin', mime => $mime, data_b64 => $b64 });
        return ['sent', item_key($item)];
    }
    return undef;
}

sub session_loop {
    my ($sock) = @_;
    setsockopt($sock, IPPROTO_TCP, TCP_NODELAY, 1);
    setsockopt($sock, SOL_SOCKET, SO_KEEPALIVE, 1);

    send_frame($sock, { type => 'auth', token => $token });
    my $ack = recv_frame_blocking($sock);
    die "authentication failed\n" unless $ack && ($ack->{type} // '') eq 'ok';

    start_helper() unless defined $h_pid || $use_fallback_pb;

    my $last_key = undef;
    my $last_oversized = undef;
    my $init = read_local_clipboard();
    if (defined $init && ($init->[0] eq 'text' || $init->[0] eq 'bin')) {
        $last_key = item_key($init);
    } elsif (defined $init && $init->[0] eq 'oversized') {
        $last_oversized = $init->[1];
    }

    $sock->blocking(0);
    my $sel = IO::Select->new($sock);
    my $rx_buf = '';
    my $now = time();
    my $last_activity = $now;
    my $last_rx = $now;
    my $last_ping = $now;
    my $peer_supports_pong = 0;

    while (!$STOP) {
        $now = time();
        my $since = $now - $last_activity;
        my $poll_wait;
        if ($since < 3.0) {
            $poll_wait = $interval < 0.05 ? $interval : 0.05;
        } elsif ($since < 10.0) {
            $poll_wait = $interval;
        } else {
            $poll_wait = $interval > $idle_interval ? $interval : $idle_interval;
        }

        my @ready = $sel->can_read($poll_wait);
        if (@ready) {
            while (1) {
                my $chunk;
                my $r = sysread($sock, $chunk, 65536);
                if (!defined $r) {
                    last if $!{EAGAIN} || $!{EWOULDBLOCK};
                    die "socket read error: $!\n";
                }
                return if $r == 0;
                $rx_buf .= $chunk;
                $last_rx = time();
            }

            while (length($rx_buf) >= 4) {
                my ($len) = unpack('N', substr($rx_buf, 0, 4));
                die "invalid frame length: $len\n" if $len == 0 || $len > $max_bytes;
                last if length($rx_buf) < 4 + $len;
                my $raw_json = substr($rx_buf, 4, $len);
                substr($rx_buf, 0, 4 + $len, '');
                my $msg = $JSON->decode($raw_json);
                my $mtype = $msg->{type} // '';
                if ($mtype eq 'clip') {
                    my $txt = $msg->{text} // '';
                    if (!ref($txt)) {
                        utf8::encode($txt);
                        my $key = 'T:' . sha256_hex($txt);
                        if (!defined $last_key || $key ne $last_key) {
                            $last_key = $key;
                            $last_activity = time();
                            write_local_text($txt);
                        }
                    }
                } elsif ($mtype eq 'clip_bin') {
                    my $mime = $msg->{mime} // '';
                    my $b64  = $msg->{data_b64} // '';
                    if (!ref($mime) && $mime eq 'image/png' && !ref($b64) && length($b64) > 0) {
                        my $raw_bin = decode_base64($b64);
                        if (length($raw_bin) <= $max_bytes) {
                            my $key = 'B:' . $mime . ':' . sha256_hex($raw_bin);
                            if (!defined $last_key || $key ne $last_key) {
                                $last_key = $key;
                                $last_activity = time();
                                write_local_bin($mime, $raw_bin);
                            }
                        }
                    }
                } elsif ($mtype eq 'ping') {
                    $sock->blocking(1);
                    send_frame($sock, { type => 'pong' });
                    $sock->blocking(0);
                } elsif ($mtype eq 'pong') {
                    $peer_supports_pong = 1;
                }
            }
        }

        $now = time();
        if (($now - $last_ping) >= $PING_INTERVAL_S) {
            $sock->blocking(1);
            send_frame($sock, { type => 'ping' });
            $sock->blocking(0);
            $last_ping = $now;
        }
        if ($peer_supports_pong && ($now - $last_rx) >= $PEER_TIMEOUT_S) {
            print STDERR "xnu-clip-guest: peer heartbeat timed out\n";
            return;
        }

        my $cur = read_local_clipboard();
        next unless defined $cur;
        my $kind = $cur->[0];
        next if $kind eq 'unchanged' || $kind eq 'empty';
        if ($kind eq 'oversized') {
            if (!defined $last_oversized || $cur->[1] ne $last_oversized) {
                $last_oversized = $cur->[1];
                print STDERR "xnu-clip-guest: skipping oversized clipboard payload (> $max_bytes bytes)\n";
            }
            next;
        }

        my $key = item_key($cur);
        if (!defined $last_key || $key ne $last_key) {
            $sock->blocking(1);
            my $res = send_clip_item($sock, $cur);
            $sock->blocking(0);
            if ($res && $res->[0] eq 'oversized') {
                if (!defined $last_oversized || $res->[1] ne $last_oversized) {
                    $last_oversized = $res->[1];
                    print STDERR "xnu-clip-guest: skipping oversized encoded clipboard ($res->[1])\n";
                }
                next;
            }
            if ($res && $res->[0] eq 'sent') {
                $last_key = $res->[1];
                $last_oversized = undef;
                $last_activity = time();
            }
        }
    }
}

print STDERR "xnu-clip-guest: connecting to $host:$port\n";
my $backoff = 0.5;
my $last_err_log = 0.0;

while (!$STOP) {
    my $sock = IO::Socket::INET->new(
        PeerAddr => $host,
        PeerPort => $port,
        Proto    => 'tcp',
        Timeout  => 3,
    );
    if (!$sock) {
        my $now = time();
        if ($now - $last_err_log >= 10.0) {
            print STDERR "xnu-clip-guest: reconnect pending ($!)\n";
            $last_err_log = $now;
        }
        sleep($backoff);
        $backoff = $backoff * 1.5;
        $backoff = 5.0 if $backoff > 5.0;
        next;
    }

    $backoff = 0.5;
    print STDERR "xnu-clip-guest: connected to $host:$port\n";
    eval { session_loop($sock); };
    if ($@ && !$STOP) {
        my $err = $@;
        $err =~ s/[\r\n]+$//;
        print STDERR "xnu-clip-guest: session ended ($err)\n";
    }
    eval { close($sock); };
    if (!$STOP) {
        sleep(0.5);
    }
}

stop_helper();
exit 0;
