#!/usr/bin/perl
# Media Playback Control — the whole module. One file, dispatching on $ARGV[0].
#
# Why Perl and not sh: reading now-playing already forces a hard dependency on
# Apple's /usr/bin/perl (see README — the adapter has to run inside an
# Apple-signed process), and JSON::PP is core. So the language is free, and it
# buys the one thing sh cannot do in a single process: select() on the adapter's
# event stream with a timeout, which is what makes the once-a-second progress
# tick cost no extra processes.
#
# Verbs:
#   start restart stop        the watcher daemon
#   playpause next prev       transport
#   seek shuffle repeat focus the rest
#   test                      self-check

use strict;
use utf8;                # the renderer measures glyphs in cells, not bytes
use warnings;
use JSON::PP;
use IO::Select;
use POSIX qw(setsid);
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use Time::HiRes qw(time);
use Time::Local qw(timegm);

my $VERB = shift(@ARGV) // '';

my $luvus     = $ENV{LUVUS_BIN_PATH} || 'luvus';
# The watcher is detached, so it cannot rely on being "in" a session: without
# this every push would go to the default server no matter which one started it.
my @LUVUS = ($luvus, length($ENV{LUVUS_SESSION} // '')
                     ? ('--session', $ENV{LUVUS_SESSION}) : ());
my $root      = $ENV{LUVUS_MODULE_ROOT} || dirname(abs_path($0));
my $state_dir = $ENV{LUVUS_MODULE_STATE_DIR}
             || ($ENV{TMPDIR} || '/tmp') . '/luvus-media-playback-control';
mkdir $state_dir unless -d $state_dir;

my $pidfile   = "$state_dir/daemon.pid";
my $statefile = "$state_dir/state.json";   # last payload, for `seek`/`shuffle`/`repeat`
my $logfile   = "$state_dir/daemon.log";

# Ids are declared in luvus-module.toml. Bar widget ids are *bare* (not
# "<module-id>:<bar-id>") — `luvus bar list` names the core widget
# "runtime-status", not "core:runtime-status".
my $BAR  = 'nowplaying';
my $DOCK = 'media';

my $J = JSON::PP->new->canonical->utf8;   # ->utf8 encodes the char strings on the way out
binmode(STDOUT, ":utf8");
binmode(STDERR, ":utf8");

# Settings. Two enums, resolved to numbers here so the rest of the file never
# has to know they were strings. Deliberately re-read at runtime rather than
# only at startup — see reload_settings.
my %REDRAW_MS = (smooth => 60, balanced => 100, low => 250);
my $TICK_MS   = 100;                               # redraw interval, ms
my $SPEC_ROWS = 3;                                 # stacked spectrum rows, 0 = off
my $SPECTRUM  = 1;
my $TITLE_W   = 28;                                # max title/artist width in the bar
my $PROG_W    = 10;                                # cells in the dock's ▓░ bar
my $SPEC_BARS = 16;                                # also the width rows align to
my @BARS;          # newest frame from the analyser, 0..1 per band
my %APP_NAME;      # bundle id -> display name; a lookup costs a subprocess
my $SOURCE = '';   # bundle id the widget follows; empty means whatever plays
my $SHOW_SOURCE = 1;   # draw the source row above the spectrum

# Named sources. Kept deliberately short — a wrong bundle id silently never
# matches, which looks identical to the feature being broken.
my %SOURCE_OF = ('apple-music' => 'com.apple.Music', 'spotify' => 'com.spotify.client');

# Apps whose AppleScript dictionary has the standard media suite. Transport for
# a pinned source has to go to that app, not to whatever MediaRemote thinks is
# playing — otherwise pausing a pinned Spotify pauses the browser instead.
my %SCRIPTABLE = ('com.apple.Music' => 1, 'com.spotify.client' => 1);

# How long an empty payload counts as a gap rather than a stop. Skipping a track
# makes the player report blank metadata for a beat before the next one lands;
# without this the dock flashes "nothing playing" between every song.
my $EMPTY_GRACE = 1.5;

# luvus passes settings in the environment, but only at spawn — and the watcher
# outlives every settings change the user makes. So the environment seeds the
# values and settings.json is polled for changes afterwards.
my $config_dir    = $ENV{LUVUS_MODULE_CONFIG_DIR}
                 || "$ENV{HOME}/.luvus/modules/config/ridho.media-playback-control";
my $settings_file = "$config_dir/settings.json";
my $settings_mtime = 0;

sub apply_settings {
    my ($s) = @_;
    my $perf = $s->{performance} || 'balanced';
    $TICK_MS = $REDRAW_MS{$perf} || $REDRAW_MS{balanced};

    my %rows_for = (off => 0, short => 2, medium => 3, tall => 4);
    my $spec = defined $s->{spectrum} ? "$s->{spectrum}" : 'medium';
    $SPEC_ROWS = exists $rows_for{$spec} ? $rows_for{$spec}
               : $spec =~ /^([0-6])$/    ? $1            # tolerate an older numeric value
               :                           $rows_for{medium};
    $SPECTRUM  = $SPEC_ROWS > 0 ? 1 : 0;

    my $src = $s->{source} || 'auto';
    $SOURCE = $src eq 'auto'   ? ''
            : $src eq 'custom' ? ($s->{source_bundle} // '')
            :                    ($SOURCE_OF{$src} // '');
    $SOURCE =~ s/^\s+|\s+$//g;

    $SHOW_SOURCE = flag($s->{show_source}, 1);
}

# Returns true when the file changed, so the caller knows to restart the analyser.
sub reload_settings {
    my @st = stat($settings_file) or return 0;
    return 0 if $st[9] == $settings_mtime;
    $settings_mtime = $st[9];
    my $raw = read_file($settings_file) // return 0;
    my $s = eval { $J->decode($raw) } or return 0;
    apply_settings($s);
    return 1;
}

# Seed from the environment luvus spawned us with; reload_settings takes over
# from there. Both paths go through apply_settings so there is one conversion.
#
# Built by scanning the environment rather than naming each key: a hand-written
# list silently forgets whatever setting was added last, and a setting that is
# never seeded sits at its code default in every freshly spawned process — the
# watcher at startup and every action verb included.
apply_settings({ map { lc(substr($_, length 'LUVUS_SETTING_')) => $ENV{$_} }
                 grep { /^LUVUS_SETTING_/ } keys %ENV });

# ...then let the persisted file win. The environment is only present when luvus
# spawned us, so a verb run straight from a shell would otherwise report the
# code defaults rather than the settings actually in force.
reload_settings();


# The player's display name, for the menu entry that focuses it. mdfind avoids
# the Automation permission an AppleScript name lookup would need, and the answer
# is cached because a bundle id changes only when the source app does.
sub app_label {
    my ($b) = @_;
    return 'the player' unless $b && $b =~ /^[\w.-]+$/;
    return $APP_NAME{$b} if exists $APP_NAME{$b};
    my ($path) = split /\n/, (qx{/usr/bin/mdfind "kMDItemCFBundleIdentifier == '$b'" 2>/dev/null} // '');
    my $name = ($path && $path =~ m{([^/]+)\.app/?$}) ? $1 : '';
    unless (length $name) { ($name = $b) =~ s/.*\.// }
    return $APP_NAME{$b} = $name;
}

# The adapter: ungive/mediaremote-adapter, vendored under vendor/.
my $adapter_dir = "$root/vendor";
my $adapter_pl  = "$adapter_dir/mediaremote-adapter.pl";
my $framework   = abs_path("$adapter_dir/MediaRemoteAdapter.framework") || '';

# MRCommand ids, from MediaRemote.
use constant { MR_TOGGLE => 2, MR_NEXT => 4, MR_PREV => 5 };


# ---------------------------------------------------------------- dispatch

my %VERBS = (
    start     => \&do_start,
    stop      => \&do_stop,
    restart   => sub { do_stop(); do_start() },
    playpause => sub { transport(MR_TOGGLE, 'playpause') },
    next      => sub { transport(MR_NEXT,   'next track') },
    prev      => sub { transport(MR_PREV,   'previous track') },
    seek      => \&do_seek,
    shuffle   => \&do_shuffle,
    repeat    => \&do_repeat,
    focus     => \&do_focus,
    pin       => \&do_pin,
    unpin     => \&do_unpin,
    test      => \&do_test,
    dump      => \&do_dump,
);

my $handler = $VERBS{$VERB}
    or die "usage: media.pl <" . join('|', sort keys %VERBS) . ">\n";
exit($handler->() || 0);

# ---------------------------------------------------------------- daemon

sub do_start {
    if (my $pid = live_pid()) {
        return 0;                                   # already watching
    }
    # Detach: the watcher has to outlive this startup subprocess.
    my $pid = fork();
    die "fork: $!\n" unless defined $pid;
    return 0 if $pid;                               # parent returns to luvus

    setsid();
    open(STDIN,  '<', '/dev/null');
    open(STDOUT, '>', $logfile);
    open(STDERR, '>&', \*STDOUT);
    $| = 1;
    write_file($pidfile, "$$\n");
    watch();
    exit 0;
}

sub do_stop {
    if (my $pid = live_pid()) { kill 'TERM', $pid; }
    unlink $pidfile;
    run(@LUVUS, 'bar', 'remove', '--id', $BAR);
    run(@LUVUS, 'ui', 'dock', 'push', '--id', $DOCK, '--rows', '[]');
    return 0;
}

sub live_pid {
    my $pid = read_file($pidfile) or return undef;
    chomp $pid;
    return ($pid =~ /^\d+$/ && kill(0, $pid)) ? $pid : undef;
}

# The spectrum analyser runs as its own process: capture and FFT have to keep a
# steady cadence, and this loop is at the mercy of `luvus` subprocess latency.
# It speaks one line of normalized floats per frame; we only ever draw the
# freshest one.
sub spectrum_start {
    return unless $SPECTRUM;
    my $bin = "$root/bin/spectrum";
    unless (-x $bin) {
        warn "no spectrum binary at $bin — run: go build -o bin/spectrum ./spectrum\n";
        $SPECTRUM = 0;
        return;
    }
    my $fps = int(1000 / $TICK_MS) || 1;
    my $pid = open(my $fh, '-|', $bin, '-bars', $SPEC_BARS, '-fps', $fps);
    unless ($pid) {
        warn "cannot start spectrum: $!\n";
        $SPECTRUM = 0;
        return;
    }
    return ($fh, $pid);
}

sub watch {
    $SIG{TERM} = $SIG{INT} = sub { unlink $pidfile; exit 0 };

    my @cmd = adapter_cmd('stream', '--no-diff', '--debounce=150');
    open(my $fh, '-|', @cmd) or die "cannot start adapter: $!\n";
    my $sel = IO::Select->new($fh);

    my ($spec, $spec_pid) = spectrum_start();
    my $spec_sel = IO::Select->new();               # for draining, separately
    if ($spec) { $sel->add($spec); $spec_sel->add($spec) }
    my $spec_retry = 0;

    my %state;                                      # newest payload from the adapter
    my %held;                                       # last one that named a track
    my $empty_since = 0;
    my %last;                                       # last pushed bytes, per surface
    my $fails = 0;                                  # consecutive luvus push failures

    while (1) {
        for my $ready ($sel->can_read($TICK_MS / 1000)) {
            if ($spec && $ready == $spec) {
                # Drain to the newest frame. If luvus pushes are slower than the
                # analyser emits, the pipe backs up; drawing the backlog would
                # show a spectrum lagging seconds behind the music.
                my $line;
                do { $line = <$spec> } while (defined $line && $spec_sel->can_read(0));
                if (defined $line) {
                    chomp $line;
                    my @v = split ' ', $line;
                    @BARS = @v if @v;
                } else {
                    # Exited — most likely the default output device changed and
                    # it bailed so we would rebuild onto the new one.
                    $sel->remove($spec); $spec_sel->remove($spec);
                    close $spec; waitpid($spec_pid, 0) if $spec_pid;
                    ($spec, $spec_pid) = (undef, undef);
                    @BARS = ();
                    $spec_retry = time() + 2;
                }
                next;
            }

            # The adapter flushes whole lines, so this does not block in practice.
            my $line = <$fh>;
            return unlink_pid() unless defined $line;   # adapter died — so do we
            my $msg = eval { $J->decode($line) } or next;
            next unless ($msg->{type} // '') eq 'data';
            %state = %{ $msg->{payload} || {} };    # --no-diff: every line is complete
            %state = () unless from_source(\%state);   # not our source: ignore it
            if (playing_something(\%state)) { %held = %state; $empty_since = 0 }
            elsif (!$empty_since)            { $empty_since = time() }
        }

        # A settings change has to reach a watcher that is already running: the
        # environment it was spawned with is a snapshot, so poll the file instead.
        if (reload_settings()) {
            %last = ();                             # force a repaint at the new size
            # Re-seed from a one-shot read: the stream only emits on change, so
            # a source switch would otherwise leave the old app's track on screen
            # (widening) or an empty widget until the next song (narrowing).
            my $fresh = adapter_get();
            %state = ($fresh && from_source($fresh)) ? %$fresh : ();
            if (playing_something(\%state)) { %held = %state; $empty_since = 0 }
            else { %held = () unless from_source(\%held); $empty_since = time() }
            if ($spec) {
                $sel->remove($spec); $spec_sel->remove($spec);
                kill 'TERM', $spec_pid if $spec_pid;
                close $spec; waitpid($spec_pid, 0) if $spec_pid;
                ($spec, $spec_pid) = (undef, undef);
            }
            @BARS = ();
            $spec_retry = $SPECTRUM ? time() : 0;   # respawn at the new rate
        }

        if ($spec_retry && time() >= $spec_retry) {
            $spec_retry = 0;
            ($spec, $spec_pid) = spectrum_start();
            if ($spec) { $sel->add($spec); $spec_sel->add($spec) }
        }

        # Draw through a track change instead of flashing the empty state at it.
        my $eff = effective_state(\%state, \%held, $empty_since, time());
        write_file($statefile, $J->encode($eff));   # what the controls act on
        $fails = render($eff, \%last) ? 0 : $fails + 1;
        # Nothing else reaps a detached process: if luvus is gone, its CLI stops
        # working, and that is how we find out.
        last if $fails >= 2;
    }
    kill 'TERM', $spec_pid if $spec_pid;
    unlink_pid();
}

sub unlink_pid { unlink $pidfile; return }

# Picks the state to draw: the live one, unless it has just gone blank and we
# still have a good one to hold on to.
sub effective_state {
    my ($now, $held, $empty_since, $at) = @_;
    return $now if playing_something($now);
    return $now unless $empty_since && $held && playing_something($held);
    return ($at - $empty_since) < $EMPTY_GRACE ? $held : $now;
}

# Returns 1 if every push luvus needed succeeded (or none were needed).
sub render {
    my ($s, $last) = @_;
    my $ok = 1;

    my $bar = bar_content($s);
    my $key = defined $bar ? $J->encode($bar) : 'none';
    if (($last->{bar} // '') ne $key) {
        $ok = 0 unless defined $bar
            ? run(@LUVUS, 'bar', 'push', '--id', $BAR,
                  '--content', $key,
                  '--compact-content', $J->encode(bar_compact($s)))
            : run(@LUVUS, 'bar', 'remove', '--id', $BAR);
        $last->{bar} = $key if $ok;
    }

    my $rows = $J->encode(dock_rows($s));
    if (($last->{dock} // '') ne $rows) {
        $ok = 0 unless run(@LUVUS, 'ui', 'dock', 'push', '--id', $DOCK, '--rows', $rows);
        $last->{dock} = $rows if $ok;
    }
    return $ok;
}

# ---------------------------------------------------------------- rendering

# Transport glyphs. NOT U+23EE/23F8/23ED (⏮⏸⏭): those have Emoji_Presentation,
# so a terminal draws them two cells wide while luvus measures them as one — the
# bar then overflows and eats the character after it.
sub glyphs { return ('◀◀', '▮▮', '▶', '▶▶') }   # prev, pause, play, next

sub play_glyph {
    my (undef, $pause, $play) = glyphs();
    return $_[0]->{playing} ? $pause : $play;
}

# The bar. Segments are concatenated with no padding of their own, so every gap
# here is a deliberate leading space — including the wide gaps that stand in for
# separators, since the `separator` segment draws a dot. `progress` segments are
# unusable (see README) and `action` must name an action declared in the manifest.
sub bar_content {
    my ($s) = @_;
    return undef unless playing_something($s);
    my ($prev, $pause, $play, $next) = glyphs();

    my @seg = ({ type => 'symbol', symbol => '♪', tone => 'accent', action => 'focus' });
    my $title = clip($s->{title}, $TITLE_W);
    push @seg, { type => 'text', text => " $title", action => 'focus' } if length $title;
    my $artist = clip($s->{artist}, $TITLE_W);
    push @seg, { type => 'text', text => " — $artist", tone => 'muted', action => 'focus' }
        if length $artist;

    push @seg, { type => 'text', text => "   $prev",              action => 'prev' },
               { type => 'text', text => ' ' . play_glyph($s),    action => 'playpause' },
               { type => 'text', text => " $next",                action => 'next' };

    my $clock = clock($s);
    push @seg, { type => 'text', text => "   $clock", tone => 'muted' } if length $clock;
    return \@seg;
}

# Tight regions: keep who and whether, drop what and how far.
sub bar_compact {
    my ($s) = @_;
    my $who = clip(($s->{artist} || $s->{title} || ''), 14);
    return [
        { type => 'symbol', symbol => '♪', tone => 'accent', action => 'focus' },
        ( length $who ? { type => 'text', text => " $who", tone => 'muted', action => 'focus' } : () ),
        { type => 'text', text => '  ' . play_glyph($s), action => 'playpause' },
    ];
}

# Draws the newest analyser frame as $SPEC_ROWS stacked rows, top row first.
# The values are real FFT magnitudes from the system audio output — see
# spectrum/. Nothing here invents motion: with no audio the analyser's own decay
# brings every band to zero and this flattens to the baseline.
#
# Stacking buys vertical resolution: one row of block glyphs has only 8 levels,
# three rows have 24. Bars sit flush against each other, so a loud passage reads
# as one solid silhouette with a stepped top edge.
sub spectrum_lines {
    # Declared inside the sub on purpose: this file exits from the dispatch table
    # near the top, so a file-scope `my @glyph = (...)` is compiled but never
    # assigned, and every bar would come out empty.
    my @glyph = (' ', '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█');
    my @vals = @BARS ? @BARS : (0) x $SPEC_BARS;
    my @lines;
    # r counts from the bottom, so reversing emits the top row first.
    for my $r (reverse 0 .. $SPEC_ROWS - 1) {
        my @cells;
        for my $v (@vals) {
            my $cell = int($v * $SPEC_ROWS * 8 + 0.5) - $r * 8;
            $cell = 0 if $cell < 0;
            $cell = 8 if $cell > 8;
            # A visible floor on the bottom row, so silence reads as a quiet
            # baseline rather than the widget having disappeared.
            $cell = 1 if $r == 0 && $cell == 0;
            push @cells, $glyph[$cell];
        }
        push @lines, join q{}, @cells;
    }
    return @lines;
}

# Names the app the widget is following and whether it is locked to it, and is
# itself the pin/unpin control. Drawn even when nothing is playing, so a pin to
# the wrong app is always recoverable from the dock rather than only from
# Settings.
sub source_row {
    my ($s) = @_;
    return { text => '◉ ' . app_label($SOURCE), action => 'unpin' }
        if length $SOURCE;
    my $b = bundle($s);
    return { text => '○ any app' } unless $b;
    return { text => '○ ' . app_label($b), action => 'pin' };
}

# Rows, top to bottom. Module docks do not scroll — draw_module_dock takes only
# as many as the slot is tall — so this is $SPEC_ROWS + 6 and no more.
#
# Transport gets one row per control because a dock row has exactly one click
# target: luvus hands a click ROW_INDEX/ROW_TEXT/ROW_VALUE and no column, so
# three glyphs side by side can only ever run one action. The upside is that the
# whole row is the target, which is a bigger hit area than three narrow glyphs.
# The bar widget is where the compact horizontal strip lives, because bar
# *segments* each carry their own action.
sub dock_rows {
    my ($s) = @_;
    my @lead = $SHOW_SOURCE ? (source_row($s)) : ();
    return [ @lead, { text => 'nothing playing' } ] unless playing_something($s);

    my $is_playing = $s->{playing} ? 1 : 0;
    my $pad = '  ';
    my @rows = @lead;

    push @rows, map { { text => $pad . $_ } } spectrum_lines() if $SPECTRUM;

    push @rows, {
        text   => '♪ ' . clip($s->{title} || app_label(bundle($s)), 40),
        dot    => $is_playing ? 'working' : 'idle',
        action => 'focus',
        menu   => [
            # Names the app Now Playing is reporting, which is the answer to
            # "which player is this actually reading?" — and focuses it.
            { title => '⧉  Open ' . app_label(bundle($s)), action => 'focus' },
            ( length $SOURCE
              ? { title => '○  Follow any app',     action => 'unpin' }
              : { title => '◉  Follow ' . app_label(bundle($s)), action => 'pin' } ),
            { title => '', action => '' },
            { title => '⏪  Back 10s',        action => 'seek', value => '-10' },
            { title => '⏩  Forward 10s',     action => 'seek', value => '+10' },
            { title => '', action => '' },
            { title => '⇄  Shuffle',          action => 'shuffle' },
            { title => '↻  Repeat',           action => 'repeat' },
            { title => '', action => '' },
            { title => '⟳  Restart watcher',  action => 'restart' },
        ],
    };

    my $sub = join ' · ', grep { length } (clip($s->{artist}, 40), clip($s->{album}, 40));
    push @rows, { text => $pad . $sub } if length $sub;

    my $clock = clock($s);
    my $modes = join '', ($s->{shuffleMode} && $s->{shuffleMode} != 1 ? ' ⇄' : ''),
                         ($s->{repeatMode}  && $s->{repeatMode}  != 1 ? ' ↻' : '');
    push @rows, { text => $pad . progress_bar($s) . ($clock ? " $clock" : '') . $modes }
        if length $clock;

    # Glyph left, label flush right, every row the same total width as the
    # spectrum — so the labels line up with each other and with the block above.
    my ($prev, $pause, $play, $next) = glyphs();
    my $button = sub {
        my ($glyph, $label, $action) = @_;
        return {
            text   => $pad . $glyph
                           . sprintf('%*s', $SPEC_BARS - length($glyph), $label),
            action => $action,
        };
    };
    push @rows, $button->($prev, 'prev', 'prev'),
                $is_playing ? $button->($pause, 'pause', 'playpause')
                            : $button->($play,  'play',  'playpause'),
                $button->($next, 'next', 'next');
    return \@rows;
}

sub progress_bar {
    my ($s) = @_;
    my ($e, $d) = (elapsed_now($s), $s->{duration});
    return '─' x $PROG_W unless defined $e && $d && $d > 0;
    my $fill = int($PROG_W * $e / $d + 0.5);
    $fill = 0 if $fill < 0;
    $fill = $PROG_W if $fill > $PROG_W;
    return ('▓' x $fill) . ('░' x ($PROG_W - $fill));
}

sub clock {
    my ($s) = @_;
    my $e = elapsed_now($s);
    return '' unless defined $e;
    my $d = $s->{duration};
    return $d && $d > 0 ? mmss($e) . '/' . mmss($d) : mmss($e);
}

# boring.notch's MusicManager.estimatedPlaybackPosition: the stream gives elapsed
# as of a timestamp, so the current position is extrapolated, not polled.
sub elapsed_now {
    my ($s) = @_;
    my $e = $s->{elapsedTime};
    return undef unless defined $e;
    return $e unless $s->{playing} && $s->{playbackRate};
    my $ts = epoch($s->{timestamp}) // return $e;
    $e += (time() - $ts) * $s->{playbackRate};
    $e = 0 if $e < 0;
    $e = $s->{duration} if $s->{duration} && $e > $s->{duration};
    return $e;
}

# True when a payload comes from the app we follow. A foreign one is treated
# exactly like an empty payload, so the grace period holds our track on screen
# instead of letting an ad or a video overwrite it.
sub from_source {
    my ($s) = @_;
    return 1 unless length $SOURCE;
    return lc(bundle($s) // '') eq lc($SOURCE) ? 1 : 0;
}

sub playing_something {
    my ($s) = @_;
    return (length($s->{title} // '') || length($s->{artist} // '')) ? 1 : 0;
}



sub bundle {
    my ($s) = @_;
    # Electron and browser helpers report the child process; the parent is the app.
    return $s->{parentApplicationBundleIdentifier} || $s->{bundleIdentifier};
}

# ---------------------------------------------------------------- controls

# MediaRemote sends to whatever it considers the now-playing app, which is not
# necessarily the one we follow. When a pinned app can be scripted, address it
# directly; otherwise MediaRemote is still the best available aim.
sub transport {
    my ($mr_command, $applescript) = @_;
    if (length $SOURCE && $SCRIPTABLE{$SOURCE}) {
        return 0 if run('/usr/bin/osascript', '-e',
                        qq{tell application id "$SOURCE" to $applescript});
    }
    return adapter_run('send', $mr_command);
}

sub module_id { return $ENV{LUVUS_MODULE_ID} || 'ridho.media-playback-control' }

# Pin to whatever is playing right now. This is the whole answer to "where do I
# find a bundle id" — you do not, you press this while the app you want is
# playing.
sub do_pin {
    my $s = load_state() or return fail('nothing playing to follow');
    my $b = bundle($s)   or return fail('that player reports no app id');
    run(@LUVUS, 'module', 'settings', module_id(), 'source_bundle', $b)
        or return fail('could not save the source');
    run(@LUVUS, 'module', 'settings', module_id(), 'source', 'custom')
        or return fail('could not save the source');
    return note('now following ' . app_label($b));
}

sub do_unpin {
    run(@LUVUS, 'module', 'settings', module_id(), 'source', 'auto')
        or return fail('could not clear the source');
    return note('now following whatever is playing');
}

# fail() reports a problem; this reports a result. Both have to be toasts,
# because a module command's output only reaches `luvus module log`.
sub note { run(@LUVUS, 'ui', 'toast', $_[0]); return 0 }

sub do_seek {
    my $delta = $ENV{LUVUS_MODULE_ROW_VALUE} // '';
    return fail("seek needs +N or -N") unless $delta =~ /^[-+]?\d+(\.\d+)?$/;
    my $s = load_state() or return fail("nothing playing");
    my $e = elapsed_now($s);
    return fail("no timeline") unless defined $e;
    my $t = $e + $delta;
    $t = 0 if $t < 0;
    $t = $s->{duration} if $s->{duration} && $t > $s->{duration};
    return adapter_run('seek', int($t * 1_000_000));    # the adapter takes microseconds
}

# MediaRemote shuffle/repeat modes: 1 = off, 2 = one (repeat only), 3 = all/on.
sub do_shuffle {
    my $s = load_state() || {};
    my $on = ($s->{shuffleMode} && $s->{shuffleMode} != 1) ? 1 : 0;
    return adapter_run('shuffle', $on ? 1 : 3);
}

sub do_repeat {
    my $s = load_state() || {};
    my $cur = $s->{repeatMode} || 1;
    my $next = $cur == 1 ? 3 : $cur == 3 ? 2 : 1;      # off → all → one → off
    return adapter_run('repeat', $next);
}

sub do_focus {
    my $s = load_state() or return fail("nothing playing");
    my $b = bundle($s) or return fail("no app to focus");
    return fail("odd bundle id: $b") unless $b =~ /^[\w.-]+$/;
    # `open -b` no longer raises an already-running app on recent macOS (verified
    # on 26.5) — the AppleScript path still does. It needs Automation permission,
    # which macOS prompts for the first time this runs.
    return run("/usr/bin/osascript", "-e", qq{tell application id "$b" to activate})
        ? 0
        : fail("cannot focus $b — allow Automation in System Settings > Privacy");
}

# There is no way to read a dock's content back out of luvus, and `ui dock push`
# answers "ok" even for rows it will not render — so this is the only way to see
# what the watcher is actually sending. It briefly runs the analyser itself, so
# the spectrum row shows real audio rather than the empty baseline.
sub do_dump {
    my $s = load_state() || {};
    if ($SPECTRUM) {
        my ($fh, $pid) = spectrum_start();
        if ($fh) {
            for (1 .. 12) {                     # let attack smoothing settle
                my $line = <$fh> // last;
                chomp $line;
                my @v = split ' ', $line;
                @BARS = @v if @v;
            }
            kill 'TERM', $pid if $pid;
            close $fh;
        }
    }
    my $d = JSON::PP->new->canonical->pretty;   # no ->utf8: STDOUT is already :utf8
    print "bar:\n",     $d->encode(bar_content($s) // []);
    print "compact:\n", $d->encode(bar_compact($s));
    print "dock:\n",    $d->encode(dock_rows($s));
    return 0;
}

# ---------------------------------------------------------------- self-check

sub do_test {
    my $fails = 0;
    my $check = sub {
        my ($name, $ok, $why) = @_;
        printf "%-42s %s\n", $name, $ok ? 'ok' : "FAIL" . ($why ? " — $why" : '');
        $fails++ unless $ok;
        return $ok;
    };

    $check->('/usr/bin/perl present',      -x '/usr/bin/perl');
    $check->('JSON::PP loads',             defined $JSON::PP::VERSION);
    $check->('adapter script present',     -f $adapter_pl, $adapter_pl);
    my $fw_ok = $check->('framework resolves to abs path',
                         $framework && $framework =~ m{^/} && -d $framework, $framework);
    # The adapter hard-fails if the Mach-O inside is missing, with a confusing error.
    $check->('framework binary present',
             $fw_ok && -f "$framework/Versions/Current/MediaRemoteAdapter");

    # The whole module rests on this: does the entitlement trampoline still work
    # on this macOS build? A non-zero exit is the "Apple closed the hole" signal.
    my $tc = "$adapter_dir/MediaRemoteAdapterTestClient";
    my $entitled = system('/usr/bin/perl', $adapter_pl, $framework, $tc, 'test') == 0;
    $check->('adapter is entitled (MediaRemote)', $entitled);

    if ($entitled) {
        my $out = qx{/usr/bin/perl \Q$adapter_pl\E \Q$framework\E get 2>/dev/null};
        my $got = eval { $J->decode($out) };
        $check->('adapter `get` returns JSON', ref $got eq 'HASH');
        $check->('payload has a timeline key',
                 ref $got eq 'HASH' && exists $got->{elapsedTime});
    }

    # Rendering: the empty state, a full track, and a track with no duration —
    # the three shapes that reach luvus. A malformed dock row makes the whole
    # push a silent no-op, so this is the check that matters most.
    my $none = {};
    $check->('empty state → no bar widget',    !defined bar_content($none));
    $check->('empty state → source row + notice', @{ dock_rows($none) } == 2);

    my $full = { title => 'Bohemian Rhapsody', artist => 'Queen',
                 album => 'A Night at the Opera', duration => 355, elapsedTime => 134,
                 playing => JSON::PP::true, playbackRate => 1,
                 bundleIdentifier => 'com.apple.Music', timestamp => iso_now() };
    my $bar = bar_content($full);
    $check->('playing → bar segments',         ref $bar eq 'ARRAY' && @$bar >= 6);
    $check->('bar has a clock',                grep { ($_->{text} // '') =~ m{^\s*\d+:\d\d/} } @$bar);
    $check->('compact bar stays short',        @{ bar_compact($full) } <= 3);
    my $rows = dock_rows($full);
    my ($g_prev, $g_pause, $g_play, $g_next) = glyphs();
    # Indices are counted from the title row, not from 0: a leading source row
    # shifts everything, and hard-coded offsets are what broke last time.
    my $t = 0; $t++ until $rows->[$t]{text} =~ /^♪ /;
    $check->('playing → SPEC_ROWS + 7 dock rows', @$rows == $SPEC_ROWS + 7);
    $check->('spectrum rows sit just above the title',
             !grep { ($rows->[$_]{text} // '') !~ /^\s*[ ▁▂▃▄▅▆▇█]+$/ } $t - $SPEC_ROWS .. $t - 1);
    $check->('title row carries the menu',      ref $rows->[$t]{menu} eq 'ARRAY');
    # One control per row, each with its own action: a dock row has exactly one
    # click target, so a shared row would run the same action for all three.
    $check->('prev/pause/next each own a row',
             $rows->[-3]{action} eq 'prev'
             && $rows->[-2]{action} eq 'playpause'
             && $rows->[-1]{action} eq 'next');
    # Every transport row the same width means the labels end in the same column.
    $check->('transport labels are flush right',
             !grep { length($rows->[$_]{text}) != length($rows->[-1]{text}) } -3 .. -1);
    $check->('transport rows are labelled',
             $rows->[-3]{text} =~ /prev$/ && $rows->[-2]{text} =~ /pause$|play$/
             && $rows->[-1]{text} =~ /next$/);
    $check->('transport width matches the spectrum',
             length($rows->[-1]{text}) == length($rows->[$t - 1]{text}));
    $check->('progress bar is PROG_W wide',    length(progress_bar($full)) == $PROG_W);

    my @lines = spectrum_lines();
    my $wide = $SPEC_BARS;                      # bars sit flush against each other
    $check->('spectrum is SPEC_ROWS tall',     @lines == $SPEC_ROWS);
    $check->('spectrum rows are all one width',!grep { length($_) != $wide } @lines);
    # Adjacent bars must touch — a space between them would mean the gapped
    # layout crept back. Spaces above a short bar are fine and expected.
    @BARS = (1) x $SPEC_BARS;
    $check->('adjacent bars touch',           (spectrum_lines())[-1] !~ / /);
    @BARS = ();
    $check->('no analyser frame → bottom row only',
             $lines[-1] eq '▁' x $SPEC_BARS
             && !grep { $lines[$_] !~ /^ +$/ } 0 .. $SPEC_ROWS - 2);
    {
        # The renderer must spread one value across the whole stack, and 0 must
        # reach the floor — that is what "falls toward zero" looks like in the dock.
        @BARS = (1) x $SPEC_BARS;
        $check->('all-one frame → every row full',
                 !grep { $_ ne '█' x $SPEC_BARS } spectrum_lines());
        @BARS = (0.5) x $SPEC_BARS;
        my @half = spectrum_lines();
        $check->('half frame → bottom full, top empty',
                 $half[-1] eq '█' x $SPEC_BARS && $half[0] =~ /^ +$/)
            if $SPEC_ROWS >= 2;
        @BARS = (0) x $SPEC_BARS;
        $check->('all-zero frame → flat floor',
                 (spectrum_lines())[-1] eq '▁' x $SPEC_BARS);
        # Taller must mean finer: 24 levels over 3 rows, not 8 repeated.
        @BARS = (0.05, 0.10, 0.15, 0.20);
        my %seen = map { $_ => 1 } grep { $_ ne ' ' } split //, (spectrum_lines())[-1];
        $check->('small differences are distinguishable', keys(%seen) >= 3);
        @BARS = ();          # leave the later checks a clean slate
    }

    # The bar concatenates segments with no padding of its own, and the glyphs
    # must be ones a terminal draws as wide as luvus measures them.
    my $btext = join '', map { $_->{text} // $_->{symbol} // '' } @$bar;
    $check->('bar segments are spaced',        $btext !~ /\S{2}—|♪\S/);
    $check->('bar has no dot separators',      !grep { $_->{type} eq 'separator' } @$bar);
    $check->('bar uses narrow glyphs',         $btext !~ /[\x{23E9}-\x{23FA}]/);

    # Track changes blank the metadata for a beat. The gap must be ridden out,
    # but a genuine stop still has to land — a grace that never expires would
    # leave a finished track on screen forever.
    my $blank = {};
    $check->('gap holds the last track',
             effective_state($blank, $full, 100, 100 + $EMPTY_GRACE / 2)->{title} eq $full->{title});
    $check->('gap expires into nothing playing',
             !playing_something(effective_state($blank, $full, 100, 100 + $EMPTY_GRACE + 0.1)));
    $check->('live state is never overridden',
             effective_state($full, { title => 'stale' }, 100, 100)->{title} eq $full->{title});
    $check->('no held track → empty shows at once',
             !playing_something(effective_state($blank, $blank, 100, 100.01)));

    my $live = { title => 'Live Stream', playing => JSON::PP::true, elapsedTime => 42,
                 playbackRate => 1, timestamp => iso_now() };
    $check->('no duration → still renders',    defined bar_content($live));
    $check->('no duration → open-ended clock', clock($live) !~ m{/});
    $check->('no duration → placeholder bar',  progress_bar($live) eq '─' x $PROG_W);

    # Settings are enums now, and the watcher outlives every change the user
    # makes — so the conversion has to be right and it has to be re-runnable.
    apply_settings({ performance => 'low', spectrum => 'off' });
    $check->('performance low → slow redraw',  $TICK_MS == $REDRAW_MS{low});
    $check->('spectrum off → no rows',         !$SPECTRUM && $SPEC_ROWS == 0);
    apply_settings({ performance => 'smooth', spectrum => 'tall' });
    $check->('performance smooth → fast redraw', $TICK_MS == $REDRAW_MS{smooth});
    $check->('spectrum "tall" → 4 rows',          $SPECTRUM && $SPEC_ROWS == 4);
    apply_settings({});
    $check->('no settings → manifest defaults',
             $TICK_MS == $REDRAW_MS{balanced} && $SPEC_ROWS == 3);
    apply_settings({ performance => 'nonsense', spectrum => 'nonsense' });
    $check->('junk settings fall back, not crash',
             $TICK_MS == $REDRAW_MS{balanced} && $SPEC_ROWS == 3);
    apply_settings({ spectrum => '2' });
    $check->('an older numeric value still maps', $SPEC_ROWS == 2);
    apply_settings({ performance => 'balanced', spectrum => 'medium' });   # restore

    # The source row is also the pin control, so it has to be present and
    # correctly wired in both directions — including when nothing is playing,
    # or a wrong pin would be unrecoverable from the dock.
    apply_settings({ source => 'auto', show_source => 1 });
    my $srow = source_row($full);
    $check->('auto source row offers to pin',  $srow->{action} eq 'pin');
    $check->('auto source row names the app',  $srow->{text} =~ /^○ /);
    apply_settings({ source => 'apple-music', show_source => 1 });
    $srow = source_row($full);
    $check->('pinned source row offers unpin', $srow->{action} eq 'unpin');
    $check->('pinned source row is marked',    $srow->{text} =~ /^◉ \S/);
    $check->('source row survives the empty state',
             dock_rows({})->[0]{action} eq 'unpin' && @{ dock_rows({}) } == 2);
    apply_settings({ source => 'auto', show_source => 0 });
    $check->('show_source off drops the row',
             dock_rows($full)->[0]{text} !~ /^[○◉]/ && @{ dock_rows({}) } == 1);
    apply_settings({ source => 'auto', show_source => 1 });
    $check->('show_source on adds exactly one row',
             @{ dock_rows($full) } == $SPEC_ROWS + 7);

    # Following one app is the whole point of the source setting: a browser ad
    # stealing the Now Playing slot must not overwrite the pinned track.
    apply_settings({ source => 'auto' });
    $check->('auto follows anything',      $SOURCE eq '' && from_source($full));
    apply_settings({ source => 'spotify' });
    $check->('named source resolves',      $SOURCE eq 'com.spotify.client');
    $check->('named source rejects others', !from_source($full));
    apply_settings({ source => 'apple-music' });
    $check->('pinned app is accepted',
             from_source({ bundleIdentifier => 'com.apple.Music', title => 'x' }));
    $check->('bundle match ignores case',
             from_source({ bundleIdentifier => 'COM.APPLE.MUSIC', title => 'x' }));
    $check->('a browser child resolves to its parent',
             from_source({ bundleIdentifier => 'com.apple.WebKit.GPU',
                           parentApplicationBundleIdentifier => 'com.apple.Music',
                           title => 'x' }));
    apply_settings({ source => 'custom', source_bundle => 'com.brave.Browser' });
    $check->('custom source resolves',     $SOURCE eq 'com.brave.Browser');
    $check->('custom source filters',
             from_source({ bundleIdentifier => 'com.brave.Browser', title => 'x' })
             && !from_source({ bundleIdentifier => 'com.microsoft.edgemac', title => 'x' }));
    apply_settings({ source => 'custom' });          # custom with nothing filled in
    $check->('empty custom falls back to auto', $SOURCE eq '' && from_source($full));
    apply_settings({ source => 'auto' });            # restore

    # The analyser is a separate program. Say whether it is built, and whether it
    # can actually reach the audio tap on this machine.
    my $specbin = "$root/bin/spectrum";
    if ($check->('spectrum analyser is built', -x $specbin,
                 'run: go build -o bin/spectrum ./spectrum')) {
        my $out = qx{"$specbin" -probe 2>&1};
        my ($rate) = $out =~ /rate=(\d+)/;
        $check->('analyser reaches the audio tap', $rate && $rate > 0, $out);
        my ($peak) = $out =~ /peak=([\d.]+)/;
        # Silence is not a failure — nothing may be playing right now.
        printf "%-42s %s\n", '  live audio seen',
               ($peak && $peak > 0) ? "yes, peak $peak" : 'no (nothing playing?)';
    }

    # Every action a segment or row references must exist in the manifest, or
    # luvus rejects the push with "module ... has no action <id>".
    my %declared = map { $_ => 1 } manifest_actions();
    my @used = grep { defined } (map { $_->{action} } @$bar),
                                (map { $_->{action} } @$rows),
                                (map { map { $_->{action} } @{ $_->{menu} || [] } } @$rows);
    my @missing = grep { length $_ && !$declared{$_} } @used;
    $check->('every action id is declared', !@missing, join(',', @missing));

    print $fails ? "\n$fails check(s) failed\n" : "\nall checks passed\n";
    return $fails ? 1 : 0;
}

sub manifest_actions {
    my $toml = read_file("$root/luvus-module.toml") // return ();
    my @blocks = split /^\[\[actions\]\]\s*$/m, $toml;
    shift @blocks;                                     # the module header
    my @ids;
    for my $b (@blocks) {
        $b =~ s/^\[.*//ms;                             # stop at the next table
        push @ids, $1 if $b =~ /^\s*id\s*=\s*"([^"]+)"/m;
    }
    return @ids;
}

# ---------------------------------------------------------------- plumbing

sub adapter_cmd { return ('/usr/bin/perl', $adapter_pl, $framework, @_) }

# The stream only speaks when something changes, so anything that needs the
# current state *now* — a source switch, for one — has to ask for it.
sub adapter_get {
    open(my $g, '-|', adapter_cmd('get')) or return undef;
    my $out = do { local $/; <$g> };
    close $g;
    my $j = eval { $J->decode($out // '') };
    return ref $j eq 'HASH' ? $j : undef;
}

sub adapter_run {
    my ($cmd, @args) = @_;
    return 0 if run(adapter_cmd($cmd, @args));
    # Not every source implements every MediaRemote command — Chromium-based
    # browsers, for one, refuse `seek`. That is the app talking, not a bug here.
    return fail("the player refused '$cmd' — not every app supports it");
}

# Runs quietly and returns true on exit 0. Module commands are capped at 64 KiB
# of output, so nothing here is allowed to be chatty.
sub run {
    my @cmd = @_;
    my $pid = fork();
    return 0 unless defined $pid;
    unless ($pid) {
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>&', \*STDOUT);
        exec { $cmd[0] } @cmd;
        exit 127;
    }
    waitpid($pid, 0);
    return $? == 0 ? 1 : 0;
}

# A module command's output only reaches `luvus module log`, so the one thing a
# user who just clicked something needs — why nothing happened — has to be a toast.
sub fail {
    my ($msg) = @_;
    warn "$msg\n";
    run(@LUVUS, 'ui', 'toast', $msg);
    return 1;
}

sub load_state {
    my $raw = read_file($statefile) or return undef;
    my $s = eval { $J->decode($raw) };
    return (ref $s eq 'HASH' && playing_something($s)) ? $s : undef;
}

sub read_file {
    open(my $fh, '<', $_[0]) or return undef;
    local $/;
    return scalar <$fh>;
}

sub write_file {
    open(my $fh, '>', $_[0]) or return 0;
    print $fh $_[1];
    close $fh;
    return 1;
}

sub epoch {
    my $ts = shift // return undef;
    return undef unless $ts =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)/;
    return eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
}

sub iso_now {
    my @t = gmtime(time());
    return sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ',
                   $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
}

sub mmss {
    my $s = int($_[0] // 0);
    $s = 0 if $s < 0;
    return $s >= 3600 ? sprintf('%d:%02d:%02d', $s / 3600, ($s / 60) % 60, $s % 60)
                      : sprintf('%d:%02d', $s / 60, $s % 60);
}

# Truncates on characters, not bytes — the bar is measured in cells.
sub clip {
    my ($t, $n) = @_;
    $t = '' unless defined $t;
    $t =~ s/\s+/ /g;
    $t =~ s/^ | $//g;
    return length($t) > $n ? substr($t, 0, $n - 1) . '…' : $t;
}

# luvus hands bools through as "true"/"false" strings.
sub flag {
    my ($v, $default) = @_;
    return $default unless defined $v && length $v;
    return $v =~ /^(0|false|off|no)$/i ? 0 : 1;
}

sub num {
    my ($v, $default, $min, $max) = @_;
    return $default unless defined $v && $v =~ /^\d+(\.\d+)?$/;
    return $v < $min ? $min : $v > $max ? $max : $v + 0;
}
