# The program of the push guard: pr-push-guard.sh, beside it, starts it and says what it is
# for. It reads a Bash-tool hook's input on standard input and answers whether to ask.
#
#   perl pr-push-guard.pl pre                 prints an ask, or nothing
#   perl pr-push-guard.pl post                prints where to look for a review after a push
#   perl pr-push-guard.pl requested <since>   reads a PR's timeline, prints a review request's time
#
# Needs perl 5.14 or later and git; every module it uses ships with perl.
use strict;
use warnings;
no warnings 'recursion';

# --- shell reader -------------------------------------------------------------------------
# Reads a command as a shell would, and follows what it runs. Three parts.
#
# 1. The lexer. parse(text) splits a command line the way a shell does (quotes, escapes,
#    comments, heredocs, groups, substitutions, case arms, functions) and returns its nodes in
#    the order they are written. A node is
#      { group => [nodes] }   ( ... ): runs in a shell of its own
#      { brace => [nodes] }   { ...; }: runs in the shell it is written in
#      a simple command       { words, assigns, redirs, list }
#    and each carries
#      pipe   a number shared by the members of one pipeline
#      after  '&&' or '||' when it runs only if what came before it ended that way
#      kw     the keywords it starts with that shape what runs: if, then, elif, else, fi,
#             loop (for, while, until, select), do, done, case, arm (a case pattern), esac
#      loop   how many loops (do ... done) it sits in
#      bg     set when it is sent to the background with &
#      def    on a group or brace that is a function's body: the function's name
#    assigns are the NAME=value words before a command; list holds words that are no command
#    (those of a `for` or `case` line, what an arithmetic holds); a redirection is
#    { op, word, here }, where here is a heredoc's text as a word.
#    A word is { text, dyn, q, gaps, subs, via, name, value, base, marks, loops }:
#      text   what the word stands for, with quotes and escapes resolved
#      dyn    '' when all of it can be read off; else how its first unreadable part is shown
#      gaps   the unreadable parts (a variable, a substitution): [place in text, how it is shown]
#      q      set when some part was quoted
#      subs   the node lists of the substitutions inside it
#      via    the node lists of the substitutions that filled a variable it uses
#      name, value   for NAME=value
#      base   set when a part of it is a folder kept from elsewhere: { id, top, temp, old, at }.
#             From place `at` in its text the word goes on from the folder the shell was in
#             where mark `id` was written ($(pwd), $PWD), from the top of that folder's repo
#             (`top`), from a new folder of its own (`temp`: $(mktemp -d)), or from the folder
#             before the last `cd` (`old`: $OLDPWD)
#      marks  the ids of the marks written in this very word
#      loops  for a gap that is a loop's variable: [which gap, the node holding the loop's list]
#    raw(word) is the word as written.
# 2. Folders. The folder a command runs in is { alts => [...] }: each alternative is
#    { at, why, shown, stack, prev }, one folder the command may be in. `at` is followed by
#    name from the session's folder the way `cd` follows it, so a folder made earlier in the
#    same command can be entered and left again; `why` is set once the text no longer says
#    where the command is; `shown` is how the last step was written; `stack` is what pushd
#    left behind; `prev` is the folder before the last change. %NEWDIR holds the folders the
#    command itself makes; %MARK the folders the shell was in where each mark was written.
# 3. The walk. run(nodes, state, ...) goes through the nodes as a shell would run them: it
#    keeps the folder, each branch of an if or a case starting where the test left it; reads
#    a script handed to a shell (bash -c, eval, a heredoc, a pipe, a file written earlier in
#    the same command); calls functions; and hands every `git` and `gh` to $HOOK{git} and
#    $HOOK{gh}, with the folders it runs in as `dir`. Each guard sets those, $WANT (whether a
#    text can hold a command it acts on) and $ENV_NAMES (the environment names it follows).
our ($src, $pos, @pending, %vars, %filled, %lists, %fnsets, %maybe, @scopes, @hazy, $loops, $conds, $testing, %holes, @hole_at, $holey, $unclosed, $unsure_here);
our ($deep, $level, $MARKS, $STEPS, $WORDS) = (0, 0, 0, 0, 0);
our ($ENVOK, $ENV_NAMES, $WANT, $TRACK, %HOOK, @TREES, %calling, %NEWDIR, %MARK, %TOP, %DEFS, @OUTER, %KNOWN, @CALL, @CALLED, @HANDED, $UNSURE);
my %KEY = map { $_ => 1 } qw(if then elif else fi do done while until ! { } time coproc function);
my %SHAPES = (if => 'if', then => 'then', elif => 'elif', else => 'else', fi => 'fi', while => 'loop', until => 'loop', do => 'do', done => 'done');
my $MAX_DEPTH = 200;       # commands nested deeper than this are not followed
my $MAX_STEPS = 200_000;   # nor is a command that makes the walk take more steps than this
my $MAX_VALUE = 4096;      # a variable holding more than this is not read off
my $MAX_ALTS = 16;         # folders a command may be in, past which the folder is not read at all
my $MAX_WORDS = 300_000;   # words a command may come to once its variables are written out

sub parse {
  my ($text, $holes) = @_;
  local *src = \$text;
  local ($pos, $loops, $conds, $testing) = (0, 0, 0, 0);
  local @pending = ();
  local %vars = ();
  local %filled = ();
  local %lists = ();
  local %fnsets = ();
  local %maybe = ();
  local @scopes = ();
  local %holes = $holes ? %$holes : ();
  local @hole_at = sort { $a <=> $b } keys %holes;
  local $holey = $holes ? 1 : 0;
  local ($unclosed, $unsure_here) = (0, 0);
  my $nodes = read_list('');
  push @TREES, $nodes;
  return $nodes;
}

# The table of variables whose value can be read off, and the one of variables filled by a
# substitution. A value is a text; undef once the name was given something unreadable; a
# { base, text } when it starts with a folder kept from elsewhere. %lists holds the words of an
# array written out in the command, and %fnsets the names each function gives a value. A
# change made inside ( ) or $( ) is written down and put back when that shell ends.
sub set_var {
  my ($table, $name, $value) = @_;
  push @{$scopes[-1]}, [$table, $name, exists $table->{$name}, $table->{$name}] if @scopes;
  $table->{$name} = $value;
}

sub open_scope { push @scopes, [] }

sub close_scope {
  for my $u (reverse @{pop @scopes}) {
    my ($table, $name, $had, $old) = @$u;
    if ($had) { $table->{$name} = $old } else { delete $table->{$name} }
  }
}

# The node lists a variable was filled from, each once and no more than 64 of them: a value
# built up from itself over and over would otherwise double them each time.
sub few {
  my (%seen, @one);
  for my $l (@_) { push @one, $l unless $seen{$l}++ }
  $#one = 63 if @one > 64;
  return @one;
}

# A value given under a condition holds for the rest of its && chain. Past that it may or may
# not have been given, so the name can no longer be read off, unless it held the same before.
sub settle_hazy {
  for my $h (splice @hazy) {
    my ($name, $had, $old) = @$h;
    my $now = $vars{$name};
    next if $had && defined $old && defined $now && !ref $old && !ref $now && $old eq $now;
    set_var(\%vars, $name, undef);
    # A name that held nothing before, in the command or around it, holds this value or none:
    # kept as what it may hold, for a guard that can check both.
    set_var(\%maybe, $name, !$had && !defined $ENV{$name} && defined $now && !ref $now ? $now : undef);
  }
}

sub read_list {
  my ($closer) = @_;
  local $deep = $deep + 1;
  die "deep\n" if $deep > $MAX_DEPTH;
  local @hazy = ();
  my (@nodes, $cmd, $naming);
  my ($pipe, $after, $cases, $pat) = (0, '', 0, 0);
  my $cont = 0;       # set while a && , || or | waits for the command after it
  my $len = length $src;
  my $begin = sub { $cmd = { words => [], assigns => [], redirs => [], pipe => $pipe, after => $after } };
  my $end = sub {
    $cmd->{feed} = [grep { $_->{pipe} == $cmd->{pipe} } @nodes[($#nodes > 7 ? $#nodes - 7 : 0) .. $#nodes]] if @nodes && $nodes[-1]{pipe} == $cmd->{pipe};
    settle($cmd);
    if (@{$cmd->{words}} || @{$cmd->{assigns}} || @{$cmd->{redirs}} || $cmd->{list}) { push @nodes, $cmd; $naming = undef }
    elsif ($cmd->{kw}) { push @nodes, $cmd }
    $begin->();
  };
  # True while nothing but keywords has been read for the command.
  my $lead = sub {
    return 0 if @{$cmd->{redirs}};
    for my $w (@{$cmd->{words}}) { return 0 if $w->{q} || $w->{dyn} ne '' || defined $w->{name} || !$KEY{$w->{text}} }
    return 1;
  };
  $begin->();
  while ($pos < $len) {
    pos($src) = $pos;
    if ($src =~ /\G(?:[ \t\r]+|\\\n)/gc) { $pos = pos $src; next }
    my $w;
    # Most of a command is plain words: one look ahead spares them every test below.
    if ($src =~ /\G(?=[^\s#;&|()<>\\0-9])/gc) { $w = read_word() }
    elsif ($src =~ /\G#[^\n]*/gc) { $pos = pos $src; next }
    elsif ($src =~ /\G\n/gc) {
      $pos = pos $src;
      read_bodies();
      # A line that ends in && or | goes on with the next one. Any other line ends here, also
      # one that ends in the } or ) of a group.
      next if $cont && !@{$cmd->{words}} && !@{$cmd->{redirs}};
      $pipe++;
      $after = '';
      $end->();
      settle_hazy();
      next;
    }
    elsif ($src =~ /\G(&>>?|\d*(?:<<<|<<-?|<>|>>|>&|<&|>\||>|<))(?!\()/gc) {
      my $op = $1;
      $cont = 0;
      $src =~ /\G[ \t]+/gc;
      $pos = pos $src;
      my $word = read_word();
      $op =~ s/^\d+//;
      my $r = { op => $op, word => $word };
      push @{$cmd->{redirs}}, $r;
      push @pending, [$op eq '<<-', $word, $r] if $op eq '<<' || $op eq '<<-';
      next;
    }
    elsif ($src =~ /\G(&&|\|\||;;&?|;&|;|&)/gc) {
      my $sep = $1;
      $pos = pos $src;
      if ($sep eq '&') {
        $cmd->{bg} = 1;
        $nodes[-1]{bg} = 1 if @nodes && !@{$cmd->{words}} && ($nodes[-1]{group} || $nodes[-1]{brace});
      }
      $pipe++;
      $after = $sep eq '&&' || $sep eq '||' ? $sep : '';
      $cont = $after ne '';
      $end->();
      settle_hazy() if $sep ne '&&';
      $pat = 1 if $cases > 0 && $sep =~ /^;[;&]/;
      next;
    }
    elsif ($src =~ /\G\|&?/gc) {
      $pos = pos $src;
      if ($pat) { $cmd->{words} = [] } else { $end->(); $cont = 1 }
      next;
    }
    elsif ($src =~ /\G\(/gc) {
      $pos = pos $src;
      $cont = 0;
      next if $pat;                      # a case pattern may open with a parenthesis
      my $ws = $cmd->{words};
      # NAME=( ... ) is an array: what it holds are words, not commands.
      if (@$ws && defined $ws->[-1]{name} && $ws->[-1]{to} == $pos - 1 && $ws->[-1]{value} eq '' && $ws->[-1]{dyn} eq '') {
        my $a = $ws->[-1];
        open_scope();
        my @depth = ($loops, $conds, $testing);
        my $in = read_list(')');
        my @subs = subs_in($in);
        ($loops, $conds, $testing) = @depth;
        close_scope();
        push @{$a->{subs}}, @subs if @subs;
        # The words it holds are kept where they are written out as plain words and the array
        # is given them whatever happens: "${NAME[@]}" then stands for each of them.
        my $plain = !grep { $_->{group} || $_->{brace} || $_->{kw} || @{$_->{redirs}} } @$in;
        my @items = map { (@{$_->{assigns}}, @{$_->{words}}) } grep { $_->{words} } @$in;
        my $old = $a->{append} ? $lists{$a->{name}} : [];
        my $sure = !($conds > 0 || $loops > 0 || $cmd->{after} ne '' || $unsure_here);
        set_var(\%lists, $a->{name}, $plain && $sure && $old && @$old + @items <= 64 ? [@$old, @items] : undef);
        $a->{arr} = 1;
        gap($a, '(...)');
        next;
      }
      # NAME() opens a function: its body is the group or brace that follows.
      if ($src =~ /\G[ \t]*\)/gc) {
        my $nm = @$ws == 1 ? $ws->[0] : @$ws == 2 && !$ws->[0]{q} && $ws->[0]{text} eq 'function' ? $ws->[1] : undef;
        if ($nm && $nm->{dyn} eq '' && !defined $nm->{name} && !@{$cmd->{redirs}}) {
          $pos = pos $src;
          $naming = $nm->{text};
          $cmd->{words} = [];
          next;
        }
      }
      # (( ... )) at the start of a command is arithmetic: nothing in it is a command, but a
      # substitution in it runs.
      if (substr($src, $pos, 1) eq '(' && $lead->()) {
        my $stop = arith_end($pos);
        if ($stop) {
          my @subs = arith_subs($pos + 1, $stop - 2);
          $end->();
          push @nodes, { words => [], assigns => [], redirs => [], list => [{ text => '', dyn => '$((...))', q => 0, subs => \@subs }],
            pipe => $pipe, after => $after, loop => $loops } if @subs;
          $pos = $stop;
          next;
        }
      }
      $pipe++ if @$ws || @{$cmd->{redirs}};
      $end->();
      open_scope();
      my @depth = ($loops, $conds, $testing);
      my $node = { group => read_list(')'), pipe => $pipe, after => $after, loop => $loops };
      ($loops, $conds, $testing) = @depth;
      close_scope();
      if (defined $naming) { $node->{def} = $naming; $naming = undef }
      push @nodes, $node;
      next;
    }
    elsif ($src =~ /\G\)/gc) {
      $pos = pos $src;
      if ($pat) { $cmd->{words} = []; $cmd->{arm} = 1; $pat = 0; next }      # the end of a case pattern: an arm starts
      $end->();
      if ($closer eq ')') { settle_hazy(); return \@nodes }
      next;
    }
    else {
      my $at = $pos;
      $w = read_word();
      if ($pos == $at) { $pos++; next }
    }

    # A word. Braces, `case ... in` and `esac` shape what follows when they stand where a
    # command starts.
    $cont = 0;
    if (!$w->{q} && $w->{dyn} eq '' && !defined $w->{name}) {
      my $t = $w->{text};
      if ($t eq '{' || $t eq '}') {
        my $ws = $cmd->{words};
        my $fn = $t eq '{' && @$ws == 2 && !$ws->[0]{q} && $ws->[0]{text} eq 'function' && $ws->[1]{dyn} eq '';
        if ($fn) { $naming = $ws->[1]{text}; $cmd->{words} = [] }
        if ($fn || $lead->()) {
          $end->();
          if ($t eq '}') {
            if ($closer eq '}') { settle_hazy(); return \@nodes }
            next;
          }
          my $body = defined $naming;
          open_scope() if $body;
          my @depth = ($loops, $conds, $testing);
          my $node = do {
            local $unsure_here = $unsure_here || $after ne '';
            { brace => read_list('}'), pipe => $pipe, after => $after, loop => $loops };
          };
          ($loops, $conds, $testing) = @depth;
          if ($body) {
            # A function's body runs when it is called, if it is: what it gives a variable
            # cannot be read off from where it is written.
            my %set = map { $_->[1] => 1 } grep { $_->[0] == \%vars } @{$scopes[-1]};
            close_scope();
            set_var(\%vars, $_, undef) for sort keys %set;
            $fnsets{$naming} = [sort keys %set];
            $node->{def} = $naming;
            $naming = undef;
          }
          push @nodes, $node;
          next;
        }
      }
      elsif ($t eq 'esac' && $cases > 0 && ($pat ? !@{$cmd->{words}} : $lead->())) {
        $cases--;
        $pat = 0;
      }
      elsif ($t eq 'in' && !$pat && @{$cmd->{words}} >= 2) {
        my $ws = $cmd->{words};
        my $k = $ws->[-2];
        my @pre = @$ws[0 .. $#$ws - 2];
        if (!$k->{q} && $k->{dyn} eq '' && $k->{text} eq 'case' && !grep { $_->{q} || $_->{dyn} ne '' || !$KEY{$_->{text}} } @pre) {
          push @$ws, $w;
          # What follows is a command of its own, in no pipeline with this line.
          $pipe++;
          $end->();
          $cases++;
          $pat = 1;
          next;
        }
      }
    }
    # ${NAME:+word} with the name set nowhere leaves no word at all.
    next if $w->{vanish} && $w->{text} eq '' && !$w->{q} && $w->{dyn} eq '' && !defined $w->{name};
    # "${NAME[@]}" alone stands for each word of an array written out earlier.
    if ($w->{items} && $w->{text} eq '' && @{$w->{gaps}} == 1 && !defined $w->{name}) {
      die "deep\n" if ($WORDS += @{$w->{items}}) > $MAX_WORDS;
      push @{$cmd->{words}}, map { { %$_ } } @{$w->{items}};
      next;
    }
    # prefix{a,b}suffix, unquoted, stands for one word for each part.
    if (!$w->{q} && $w->{dyn} eq '' && !defined $w->{name} && length $w->{text} < 4096
        && ($w->{text} =~ tr/{//) == 1 && ($w->{text} =~ tr/}//) == 1 && $w->{text} =~ /^([^{]*)\{([^}]*,[^}]*)\}(.*)$/s) {
      my ($pre, $in, $post) = ($1, $2, $3);
      push @{$cmd->{words}}, map { { %$w, text => "$pre$_$post" } } split /,/, $in, -1;
      next;
    }
    if ($w->{split} && $w->{dyn} eq '' && !defined $w->{name}) {
      # An unquoted variable holding several words stands for each of them. What a name is
      # given is not split: NAME=$other holds all of it.
      my @parts = split ' ', $w->{text};
      die "deep\n" if ($WORDS += @parts) > $MAX_WORDS;
      push @{$cmd->{words}}, map { { text => $_, dyn => '', q => 0, of => $w->{of}, at => $w->{at}, to => $w->{to}, via => $w->{via} } } @parts;
      next;
    }
    push @{$cmd->{words}}, $w;
  }
  read_bodies();
  $end->();
  settle_hazy();
  return \@nodes;
}

# Where an arithmetic (( ... )) ends, given the place of its second parenthesis; 0 when the
# parentheses there are groups instead: arithmetic closes with both at once.
sub arith_end {
  my ($p) = @_;
  my $open = 0;
  pos($src) = $p;
  while ($src =~ /[()'"\\]/g) {
    my $ch = substr($src, pos($src) - 1, 1);
    if ($ch eq '(') { $open++ }
    elsif ($ch eq ')') {
      next if --$open;
      return substr($src, pos($src), 1) eq ')' ? pos($src) + 1 : 0;
    }
    elsif ($ch eq '\\') { pos($src) = pos($src) + 1 }
    elsif ($ch eq "'") { $src =~ /\G[^']*'/gc or return 0 }
    else { $src =~ /\G(?:[^"\\]|\\.)*"/gcs or return 0 }
  }
  return 0;
}

# The substitutions written inside an arithmetic, between two places in the text.
sub arith_subs {
  my ($from, $to) = @_;
  my $text = substr($src, $from, $to - $from);
  return unless $text =~ /\$\(|`/;
  return @{read_here($text)->{subs} || []};
}

# The substitutions inside every word of a list of nodes.
sub subs_in {
  my ($nodes) = @_;
  my @subs;
  for my $n (@$nodes) {
    if (my $in = $n->{group} || $n->{brace}) { push @subs, subs_in($in); next }
    for my $w (@{$n->{words}}, @{$n->{assigns}}, @{$n->{list} || []}, map { $_->{word} } @{$n->{redirs}}) {
      push @subs, @{$w->{subs}} if $w->{subs};
    }
  }
  return @subs;
}

# Drops the keywords a command starts with, keeping those that shape what runs; sets its
# NAME=value words apart; and keeps the tables of variables.
sub settle {
  my ($c) = @_;
  my @w = @{$c->{words}};
  my @kw = $c->{arm} ? ('arm') : ();
  while (@w && !$w[0]{q} && $w[0]{dyn} eq '' && !defined $w[0]{name} && $KEY{$w[0]{text}}) {
    my $k = shift(@w)->{text};
    push @kw, $SHAPES{$k} if $SHAPES{$k};
    if    ($k eq 'do')   { $loops++; $testing = 0 }
    elsif ($k eq 'done') { $loops-- if $loops > 0; $conds-- if $conds > 0 }
    elsif ($k eq 'fi')   { $conds-- if $conds > 0 }
    elsif ($k eq 'if' || $k eq 'while' || $k eq 'until') { $conds++; $testing = 1 }
    elsif ($k eq 'elif') { $testing = 2 }
    elsif ($k eq 'then') { $testing = 0 }
  }
  # What an `if` or a `while` tests always runs, so it sits one condition less deep than what
  # the test decides. An `elif` is tested only when the tests before it failed.
  my $depth = $testing == 1 ? $conds - 1 : $conds;
  if (@w && !$w[0]{q} && $w[0]{dyn} eq '' && $w[0]{text} =~ /^(?:for|select|case|esac|in)$/) {
    my $k = $w[0]{text};
    if ($k eq 'esac') { $conds-- if $conds > 0; push @kw, 'esac' }
    elsif ($k ne 'in') {
      $conds++;
      push @kw, $k eq 'case' ? 'case' : 'loop';
      if ($k ne 'case' && @w > 1 && $w[1]{dyn} eq '') {
        # A loop's variable takes each word of its list in turn: it cannot be read off, but
        # the list can.
        my @list = @w > 3 ? @w[3 .. $#w] : ();
        set_var(\%vars, $w[1]{text}, undef);
        set_var(\%filled, $w[1]{text}, @list ? [[{ words => \@list, assigns => [], redirs => [], pipe => 0, each => 1, loop => 1 }]] : undef);
      }
    }
    $c->{list} = [@w] if grep { $_->{subs} || $_->{marks} } @w;
    @w = ();
  }
  $c->{kw} = \@kw if @kw;
  push @{$c->{assigns}}, shift @w while @w && defined $w[0]{name};
  my @set = @w ? () : @{$c->{assigns}};
  if (@w && !$w[0]{q} && $w[0]{dyn} eq '' && $w[0]{text} =~ /^(?:export|local|declare|typeset|readonly)$/) {
    @set = grep { defined $_->{name} } @w[1 .. $#w];
  }
  my $unsure = $depth > 0 || $c->{after} ne '' || $unsure_here;
  for my $a (@set) {
    my $name = $a->{name};
    my $old = $vars{$name};
    my $value = $a->{dyn} eq '' ? $a->{value} : undef;
    # A value that starts with a kept folder ($(pwd), the top of the repo) is kept as that.
    $value = { base => { %{$a->{base}} }, text => $a->{value} } if $a->{base} && $a->{base}{at} == $a->{eq} && @{$a->{gaps}} == 1;
    if ($a->{append}) { $value = defined $old && defined $value && !ref $old && !ref $value ? $old . $value : undef }
    $value = undef if defined $value && !ref $value && length $value > $MAX_VALUE;
    push @hazy, [$name, exists $vars{$name}, $old] if $unsure;
    set_var(\%vars, $name, $value);
    set_var(\%lists, $name, undef) if exists $lists{$name} && !$a->{arr};
    my @from = (@{$a->{subs} || []}, @{$a->{via} || []});
    push @from, @{$filled{$name}} if ($unsure || $a->{append}) && $filled{$name};
    @from = few(@from);
    set_var(\%filled, $name, @from ? \@from : undef);
  }
  if (@w && $w[0]{dyn} eq '' && !$w[0]{q}) {
    # What takes a value away, or gives one that cannot be read off: `unset`, `printf -v`,
    # `mapfile`, and a function called here that gives values in its body.
    my $t = $w[0]{text};
    my @names = $t eq 'unset' ? map { $_->{text} } grep { $_->{dyn} eq '' && $_->{text} !~ /^-/ } @w[1 .. $#w]
      : $t eq 'printf' && @w > 2 && $w[1]{dyn} eq '' && $w[1]{text} eq '-v' && $w[2]{dyn} eq '' ? ($w[2]{text})
      : $t =~ /^(?:mapfile|readarray)$/ && @w > 1 && $w[-1]{dyn} eq '' ? ($w[-1]{text})
      : $t =~ /^([A-Za-z_][A-Za-z0-9_]*)\[[^\]]*\]\+?=/ ? ($1)
      : $fnsets{$t} ? @{$fnsets{$t}} : ();
    for my $name (grep { /^[A-Za-z_][A-Za-z0-9_]*$/ } @names) {
      set_var(\%vars, $name, undef);
      set_var(\%lists, $name, undef) if exists $lists{$name};
    }
  }
  if (@w && $w[0]{dyn} eq '' && $w[0]{text} eq 'read') {
    # `read` gives its names what it is fed: a file redirected in, a here-string, or what the
    # commands before it in its pipeline print.
    my @fed = map { $_->{word} } grep { $_->{op} eq '<' || $_->{op} eq '<<<' } @{$c->{redirs}};
    my @from = @fed ? ([{ words => [grep { $_->{dyn} eq '' } @fed], assigns => [], redirs => [], pipe => 0, each => 1 }]) : ();
    push @from, map { (@{$_->{subs} || []}, @{$_->{via} || []}) } @fed;
    # A heredoc it is given is what the command itself prints.
    push @from, [$c] if grep { $_->{op} =~ /^<<-?$/ } @{$c->{redirs}};
    push @from, $c->{feed} if $c->{feed} && @{$c->{feed}};
    for my $x (@w[1 .. $#w]) {
      next unless $x->{dyn} eq '' && $x->{text} =~ /^[A-Za-z_]/;
      set_var(\%vars, $x->{text}, undef);
      set_var(\%filled, $x->{text}, @from ? [@from] : undef);
    }
  }
  $c->{words} = \@w;
  $c->{loop} = $loops;
}

# Notes a part of a word that cannot be read off.
sub gap {
  my ($w, $shown, $may) = @_;
  push @{$w->{gaps}}, [length $w->{text}, $shown, $may];
  $w->{dyn} = $shown if $w->{dyn} eq '';
}

sub read_word {
  my $w = { text => '', dyn => '', q => 0, of => \$src, at => $pos };
  my $len = length $src;
  pos($src) = $pos;
  if ($src =~ /\G([A-Za-z_][A-Za-z0-9_]*)(\+?)=/gc) {
    $w->{name} = $1;
    $w->{append} = 1 if $2 ne '';
    $w->{text} = substr($src, $pos, pos($src) - $pos);
    $w->{eq} = length $w->{text};
    $pos = pos $src;
  }
  if ($src =~ /\G~(?=[\/\s;&|()<>]|\z)/gc) { $w->{text} .= defined $ENV{HOME} ? $ENV{HOME} : '~'; $pos = pos $src }
  my $first = $pos;
  while ($pos < $len) {
    if ($holey && (my $h = $holes{$pos})) { gap($w, $h->[1]); $pos += $h->[0]; next }
    my $ch = substr($src, $pos, 1);
    last if $pos > $first && $ch =~ /[\s;&|()<>]/;
    if ($ch eq '$' && substr($src, $pos, 3) eq '$((') {
      my $stop = arith_end($pos + 2);
      if ($stop) { push @{$w->{subs}}, arith_subs($pos + 3, $stop - 2); gap($w, '$((...))'); $pos = $stop; next }
    }
    pos($src) = $pos;
    if    ($src =~ /\G([^\s;&|()<>'"\\`\$]+)/gc)  { $w->{text} .= $1 }
    elsif ($src =~ /\G'([^']*)'/gc)               { $w->{text} .= $1; $w->{q} = 1 }
    elsif ($src =~ /\G'([^']*)\z/gc)              { $w->{text} .= $1; $w->{q} = 1 }
    elsif ($src =~ /\G\$'([^'\\]*(?:\\.[^'\\]*)*)'?/gcs) { $w->{text} .= ansi($1); $w->{q} = 1 }
    elsif ($src =~ /\G\$?"/gc)                    { $pos = pos $src; read_dq($w); $w->{q} = 1; next }
    elsif ($src =~ /\G((?:\\[^\n])+)/gc)          { (my $t = $1) =~ s/\\(.)/$1/gs; $w->{text} .= $t; $w->{q} = 1 }
    elsif ($src =~ /\G\\\n/gc)                    { }
    elsif ($src =~ /\G\\\z/gc)                    { $w->{text} .= '\\' }
    elsif ($src =~ /\G[<>]\(/gc)                  { $pos = pos $src; read_sub($w, 'file'); next }
    elsif ($src =~ /\G\$\(/gc)                    { $pos = pos $src; read_sub($w, '', 1); next }
    elsif ($src =~ /\G`/gc)                       { $pos = pos $src; read_tick($w, '', 1); next }
    elsif ($src =~ /\G\$\{/gc)                    { $pos = pos $src; read_brace($w, 0); next }
    elsif ($src =~ /\G\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?\$!-])/gc) { var($w, $1, 0) }
    elsif ($src =~ /\G\$/gc)                      { $w->{text} .= '$' }
    else                                          { last }
    $pos = pos $src;
  }
  $w->{to} = $pos;
  $w->{value} = substr($w->{text}, $w->{eq}) if defined $w->{name};
  return $w;
}

# The inside of double quotes, from just after the opening quote. A heredoc's text is read the
# same way, with nothing to close it and its quotes left as they are.
sub read_dq {
  my ($w, $here) = @_;
  my $len = length $src;
  while ($pos < $len) {
    if ($holey && (my $h = $holes{$pos})) { gap($w, $h->[1]); $pos += $h->[0]; next }
    if (substr($src, $pos, 3) eq '$((') {
      my $stop = arith_end($pos + 2);
      if ($stop) { push @{$w->{subs}}, arith_subs($pos + 3, $stop - 2); gap($w, '$((...))'); $pos = $stop; next }
    }
    pos($src) = $pos;
    if    ($src =~ /\G([^"\\\$`]+)/gc)     { $w->{text} .= $1 }
    elsif ($src =~ /\G"/gc)                { if ($here) { $w->{text} .= '"' } else { $pos = pos $src; return } }
    elsif ($src =~ /\G((?:\\\\)+)/gc)      { $w->{text} .= '\\' x (length($1) / 2) }
    elsif ($src =~ /\G\\([\$`])/gc)        { $w->{text} .= $1 }
    elsif (!$here && $src =~ /\G\\"/gc)    { $w->{text} .= '"' }
    elsif ($src =~ /\G\\\n/gc)             { }
    elsif ($src =~ /\G\$\(/gc)             { $pos = pos $src; read_sub($w); next }
    elsif ($src =~ /\G`/gc)                { $pos = pos $src; read_tick($w); next }
    elsif ($src =~ /\G\$\{/gc)             { $pos = pos $src; read_brace($w, 1); next }
    elsif ($src =~ /\G\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?\$!-])/gc) { var($w, $1, 1) }
    elsif ($src =~ /\G([\\\$])/gc)         { $w->{text} .= $1 }
    else                                   { last }
    $pos = pos $src;
  }
  $pos = $len;
}

# ${ ... }, from just after its opening. ${NAME} is a variable. ${NAME:-word}, ${NAME:=word}
# and ${NAME:+word} are read off where the text says whether the name holds anything. Any other
# form cannot be read off, but a substitution inside it still runs, and what that prints may
# be what the name holds from then on or what the word stands for.
sub read_brace {
  my ($w, $quoted) = @_;
  local $deep = $deep + 1;
  die "deep\n" if $deep > $MAX_DEPTH;
  my $len = length $src;
  pos($src) = $pos;
  if ($src =~ /\G([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?\$!-])\}/gc) { $pos = pos $src; var($w, $1, $quoted); return }
  if ($src =~ /\G([A-Za-z_][A-Za-z0-9_]*)\[[@*]\]\}/gc) {
    # Every word of an array: unreadable as part of a word, and read off where it is the whole
    # of one (the list of commands takes it from `items`).
    $pos = pos $src;
    $w->{items} = $lists{$1} if $lists{$1} && !$w->{items};
    gap($w, '${' . $1 . '[@]}');
    return;
  }
  my $name = $src =~ /\G[#!=^~]?([A-Za-z_][A-Za-z0-9_]*)/gc ? $1 : '';
  my $op = $src =~ /\G(:?[-=+])/gc ? $1 : '';
  $pos = pos $src;
  my $in = { text => '', dyn => '', q => 0 };
  while ($pos < $len) {
    if ($holey && (my $h = $holes{$pos})) { gap($in, $h->[1]); $pos += $h->[0]; next }
    pos($src) = $pos;
    if    ($src =~ /\G\}/gc)                     { $pos = pos $src; last }
    elsif ($quoted ? $src =~ /\G([^}\\"`\$]+)/gc : $src =~ /\G([^}\\'"`\$]+)/gc) { $in->{text} .= $1 }
    elsif ($src =~ /\G\\(.)/gcs)                 { $in->{text} .= $1 }
    elsif (!$quoted && $src =~ /\G'([^']*)'?/gc) { $in->{text} .= $1 }
    elsif ($src =~ /\G"/gc)                      { $pos = pos $src; read_dq($in); next }
    elsif ($src =~ /\G\$\{/gc)                   { $pos = pos $src; read_brace($in, $quoted); next }
    elsif ($src =~ /\G\$\(/gc)                   { $pos = pos $src; read_sub($in, 1); next }
    elsif ($src =~ /\G`/gc)                      { $pos = pos $src; read_tick($in, 1); next }
    elsif ($src =~ /\G\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?\$!-])/gc) { var($in, $1, 1) }
    elsif ($src =~ /\G([\\\$])/gc)               { $in->{text} .= $1 }
    else                                         { last }
    $pos = pos $src;
  }
  push @{$w->{subs}}, @{$in->{subs}} if $in->{subs};
  my $held = $name ne '' ? $vars{$name} : undef;
  my $known = defined $held && !ref $held && $held ne '';
  my $nowhere = $name ne '' && !exists $vars{$name} && !defined $ENV{$name};
  my $around = $name ne '' && !exists $vars{$name} && defined $ENV{$name} && $ENV{$name} ne '';
  my @from = few(@{$in->{subs} || []}, @{$in->{via} || []}, $name ne '' && $filled{$name} ? @{$filled{$name}} : ());
  if ($op =~ /\+/) {
    # ${NAME:+word}: the word when the name holds something, nothing when it is set nowhere.
    if ($nowhere) { $w->{vanish} = 1; return }
    if (($known || $around) && $in->{dyn} eq '') { $w->{text} .= $in->{text}; push @{$w->{via}}, @from if @from; return }
  }
  elsif ($op ne '') {
    if ($known) {
      # The name holds something, so the word after the operator is not used.
      $w->{text} .= $held;
      push @{$w->{via}}, @{$filled{$name}} if $filled{$name};
      return;
    }
    if ($around && $ENVOK) { $w->{text} .= $ENV{$name}; return }
    if ($nowhere && $in->{dyn} eq '') {
      # The name is set nowhere, in the command or around it, so the word after the operator
      # stands; with = the name holds it from then on.
      $w->{text} .= $in->{text};
      push @{$w->{via}}, @from if @from;
      if ($op =~ /=/) {
        set_var(\%vars, $name, $in->{text});
        set_var(\%filled, $name, \@from) if @from;
      }
      return;
    }
    if ($op =~ /=/ && $name ne '') {
      set_var(\%vars, $name, undef);
      set_var(\%filled, $name, \@from) if @from;
    }
  }
  push @{$w->{via}}, @from if @from;
  gap($w, '${' . ($name ne '' ? $name : '...') . '}');
}

sub read_sub {
  my ($w, $opaque, $bare) = @_;
  open_scope();
  my @depth = ($loops, $conds, $testing);
  my $list = read_list(')');
  ($loops, $conds, $testing) = @depth;
  close_scope();
  note($w, $list, $opaque, $bare);
}

sub read_tick {
  my ($w, $opaque, $bare) = @_;
  my $inner;
  pos($src) = $pos;
  if ($src =~ /\G([^`\\]*(?:\\.[^`\\]*)*)`/gcs) { $inner = $1; $pos = pos $src }
  else { $inner = substr($src, $pos); $pos = length $src }
  $inner =~ s/\\([`\\\$])/$1/g;
  open_scope();
  my @depth = ($loops, $conds, $testing);
  my $list = do {
    local *src = \$inner;
    local $pos = 0;
    local @pending = ();
    local %holes = ();
    local @hole_at = ();
    local $holey = 0;
    read_list('');
  };
  ($loops, $conds, $testing) = @depth;
  close_scope();
  note($w, $list, $opaque, $bare);
}

# Makes a word go on from a folder kept elsewhere: the one the shell is in where this is
# written ('pwd'), the top of that folder's repo ('top'), or a new folder of its own that
# mktemp makes ('temp'). The walk fills in which folder that is.
sub based {
  my ($w, $kind, $shown) = @_;
  my $id = ++$MARKS;
  push @{$w->{marks}}, $id;
  $w->{base} = { id => $id, $kind => 1, at => length $w->{text} } if !$w->{gaps} && !$w->{base};
  gap($w, $shown);
}

# Records a substitution in its word. A few say what they print: `pwd` is the folder the
# command is in, `git rev-parse --show-toplevel` (or --show-cdup) leads to the top of its repo,
# `mktemp` names a new file or folder that nothing else has, `echo` and a plain `printf` print
# their own words, and `command -v` or `which` the program they are asked for, which is all a
# reader of commands needs of its path.
sub note {
  my ($w, $list, $opaque, $bare) = @_;
  push @{$w->{subs}}, $list;
  my $one = @$list == 1 ? $list->[0] : undef;
  if (!$opaque && $one && $one->{words} && !@{$one->{redirs}} && !@{$one->{assigns}}) {
    my @t = map { $_->{dyn} eq '' ? $_->{text} : "\0" } @{$one->{words}};
    my $said = join ' ', @t;
    my $start = length($w->{text}) == ($w->{eq} || 0) && !$w->{gaps};
    if ($said eq 'pwd') { based($w, 'pwd', '$PWD'); return }
    if ($said =~ /^git rev-parse --show-(?:toplevel|cdup)$/) { based($w, 'top', '$(git rev-parse --show-toplevel)'); return }
    if ($t[0] eq 'mktemp') { based($w, 'temp', '$(mktemp)'); return }
    if ($said eq 'git rev-parse --git-dir') { based($w, 'top', '$(git rev-parse --git-dir)'); $w->{text} .= '/.git'; return }
    my @e = @t;
    splice(@e, 1, 1) if @e > 2 && $e[0] eq 'echo' && $e[1] eq '-n';
    if (@e > 1 && $e[0] eq 'echo' && !grep { /\0/ || /^-/ } @e[1 .. $#e]) {
      my $out = join ' ', @e[1 .. $#e];
      # Outside quotes, the words it prints are words each.
      $w->{split} = 1 if $bare && $out =~ /\s/;
      $w->{text} .= $out;
      return;
    }
    if (@t == 2 && $t[0] eq 'printf' && $t[1] !~ /[\0%\\]/) { $w->{text} .= $t[1]; return }
    if (@t == 3 && $t[0] eq 'printf' && $t[1] =~ /^%s(?:\\n)?$/ && $t[2] !~ /\0/) { $w->{text} .= $t[2]; return }
    if ($start && ($said =~ /^command -v ([\w.+-]+)$/ || $said =~ /^which ([\w.+-]+)$/)) { $w->{text} .= $1; return }
  }
  $w->{proc} = 1 if $opaque && $opaque eq 'file';
  gap($w, '$(...)');
}

sub var {
  my ($w, $name, $quoted) = @_;
  my $v = $vars{$name};
  if (ref $v) {
    # A folder kept in the variable: the word goes on from it, if nothing unreadable came before.
    my $first = !$w->{gaps} && !$w->{base};
    $w->{base} = { %{$v->{base}}, at => length $w->{text} } if $first;
    gap($w, '${' . $name . '}');
    $w->{text} .= $v->{text} if $first;
  }
  elsif (defined $v) {
    $w->{split} = 1 if !$quoted && $v =~ /\s/;
    $w->{text} .= $v;
  }
  elsif (exists $vars{$name}) {
    gap($w, '${' . $name . '}', $maybe{$name});
    # A loop's variable: the word may stand for each word of the loop's list.
    my $from = $filled{$name};
    push @{$w->{loops}}, [$#{$w->{gaps}}, $from->[0][0]] if $from && @$from == 1 && @{$from->[0]} == 1 && $from->[0][0]{loop};
  }
  elsif ($name eq 'HOME' && defined $ENV{HOME}) { $w->{text} .= $ENV{HOME} }
  elsif ($name eq 'PWD') { based($w, 'pwd', '$PWD') }
  elsif ($name eq 'OLDPWD') {
    $w->{base} = { old => 1, at => length $w->{text} } if !$w->{gaps} && !$w->{base};
    gap($w, '$OLDPWD');
  }
  elsif (defined $KNOWN{$name}) { $w->{text} .= $KNOWN{$name} }
  elsif ($ENVOK && $name =~ /^[A-Za-z_]/ && defined $ENV{$name}) { $w->{text} .= $ENV{$name} }
  else { gap($w, '${' . $name . '}') }
  if ($filled{$name}) {
    push @{$w->{via}}, @{$filled{$name}};
    @{$w->{via}} = few(@{$w->{via}}) if @{$w->{via}} > 64;
  }
}

sub ansi {
  my ($s) = @_;
  my %e = (n => "\n", t => "\t", r => "\r", e => "\e", a => "\a");
  $s =~ s/\\(.)/exists $e{$1} ? $e{$1} : $1/ges;
  return $s;
}

# Gives each heredoc opened on the line just read its text: the lines up to its closing word.
sub read_bodies {
  while (my $h = shift @pending) {
    my ($tabs, $word, $r) = @$h;
    (my $closing = raw($word)) =~ tr/'"\\//d;
    my $len = length $src;
    my $from = $pos;
    my $stop;
    while ($pos < $len) {
      pos($src) = $pos;
      $src =~ /\G([^\n]*)(\n|\z)/gc;
      my ($line, $nl, $at) = ($1, $2, $pos);
      $pos = pos $src;
      $line =~ s/^\t+// if $tabs;
      if ($line eq $closing) { $stop = $at; last }
      last if $nl eq '';
    }
    my $closed = defined $stop;
    $stop = $pos unless $closed;
    my $body = substr($src, $from, $stop - $from);
    $body =~ s/^\t+//mg if $tabs;
    # A heredoc that is never closed takes the rest of the text, as it stands. What was read as
    # one may be none, so those lines are read as commands as well.
    $r->{here} = $word->{q} || !$closed ? { text => $body, dyn => '', q => 1 } : read_here($body, $tabs ? undef : $from);
    if (!$closed) {
      die "deep\n" if ++$unclosed > 20;
      $pos = $from;
    }
  }
}

# A heredoc's text when its closing word is written without quotes: the shell fills in its
# variables and runs its substitutions.
sub read_here {
  my ($body, $from) = @_;
  my $w = { text => '', dyn => '', q => 1 };
  if ($body !~ /[\$`\\]/) { $w->{text} = $body; return $w }
  my %inside;
  if ($holey && defined $from) {
    # The unreadable parts that lie inside this text: found by halving, since a script can
    # hold thousands of heredocs.
    my ($to, $lo, $hi) = ($from + length $body, 0, scalar @hole_at);
    while ($lo < $hi) { my $mid = ($lo + $hi) >> 1; if ($hole_at[$mid] < $from) { $lo = $mid + 1 } else { $hi = $mid } }
    for (; $lo < @hole_at && $hole_at[$lo] < $to; $lo++) { $inside{$hole_at[$lo] - $from} = $holes{$hole_at[$lo]} }
  }
  open_scope();
  my @depth = ($loops, $conds, $testing);
  {
    local *src = \$body;
    local $pos = 0;
    local @pending = ();
    local %holes = %inside;
    local @hole_at = sort { $a <=> $b } keys %inside;
    local $holey = %inside ? 1 : 0;
    read_dq($w, 1);
  }
  ($loops, $conds, $testing) = @depth;
  close_scope();
  return $w;
}

sub raw {
  my ($w) = @_;
  return $w->{raw} if defined $w->{raw};
  return defined $w->{text} ? $w->{text} : '' unless $w->{of};
  return substr(${$w->{of}}, $w->{at}, $w->{to} - $w->{at});
}

sub brief { my $t = $_[0]; $t =~ s/\s+/ /g; return length $t > 60 ? substr($t, 0, 57) . '...' : $t }

# The name a word runs by: its text without the folders before it, or '' when it cannot be
# read off. prog() is the same in lower case, for programs found on disk, where a file system
# may not tell `GIT` from `git`.
sub base { my $t = $_[0]{dyn} eq '' ? $_[0]{text} : ''; $t =~ s{.*/}{}s; return $t }
# A program's name as it is compared: without its folder and in lower case. A name that ends
# in .exe is Windows' way of writing one: it is taken without that ending, and without the
# folder where its path is written with backslashes.
sub prog {
  my $p = lc base($_[0]);
  if ($p =~ s{\.exe$}{}) { $p =~ s{.*\\}{}s }
  return $p;
}

# A word as the text of a script: its readable parts, with each unreadable part written the
# way it is shown. The second value says where those parts are, so that parse() reads each as
# one unreadable piece of a word.
sub code_of {
  my ($w) = @_;
  return ($w->{text}, undef) unless $w->{gaps};
  my ($code, $done, %at) = ('', 0);
  for my $g (@{$w->{gaps}}) {
    my ($place, $shown) = @$g;
    $code .= substr($w->{text}, $done, $place - $done);
    $done = $place;
    $at{length $code} = [length $shown, $shown];
    $code .= $shown;
  }
  $code .= substr($w->{text}, $done);
  return ($code, \%at);
}

# Several pieces as one word: words, or plain texts, with a separator between them. `eval` and
# `echo` join theirs with a blank; what several commands print comes line after line.
sub joined {
  my ($sep, @parts) = @_;
  my $j = { text => '', dyn => '', q => 1 };
  for my $i (0 .. $#parts) {
    $j->{text} .= $sep if $i;
    my $p = $parts[$i];
    if (!ref $p) { $j->{text} .= $p; next }
    my $shift = length $j->{text};
    push @{$j->{gaps}}, map { [$_->[0] + $shift, $_->[1]] } @{$p->{gaps}} if $p->{gaps};
    $j->{text} .= $p->{text};
  }
  $j->{dyn} = $j->{gaps}[0][1] if $j->{gaps};
  return $j;
}

sub git_out {
  my @args = @_;
  my $pid = open(my $fh, '-|');
  return unless defined $pid;
  if (!$pid) { exec 'git', @args; exit 127 }
  my $out = do { local $/; <$fh> };
  close $fh;
  return if $? != 0 || !defined $out;
  $out =~ s/\n+\z//;
  return $out;
}

# --- folders

sub alt_copy { return { %{$_[0]}, stack => [@{$_[0]{stack} || []}] } }
sub dirs_copy { return { alts => [map { alt_copy($_) } @{$_[0]{alts}}] } }
# The folders alone, without what pushd left behind: all that a kept folder is asked for.
sub dirs_light { return { alts => [map { { at => $_->{at}, why => $_->{why}, shown => $_->{shown}, prev => $_->{prev} } } @{$_[0]{alts}}] } }

# A folder's name as the shell writes it. Windows also writes C:\x or C:/x for what the shell
# there calls /c/x: that is how Claude Code names a session's folder, and how git answers. Where
# the name goes up with `..`, only its drive is put another way, so that the step up is still
# followed from the folder it leaves. Anywhere but Windows, a name is left as it is.
my $WINDOWS = $^O =~ /^(?:msys|cygwin)$/;
sub shell_path {
  my ($p) = @_;
  return $p unless $WINDOWS && defined $p;
  $p =~ tr{\\}{/};
  return $p unless $p =~ m{^([A-Za-z]:/)(.*)\z}s;
  my ($drive, $rest) = ($1, $2);
  return Cygwin::win_to_posix_path($p) unless "/$rest/" =~ m{/\.\./};
  return Cygwin::win_to_posix_path($drive) . $rest;
}

# The full name of a folder written relative to an alternative.
sub path_from {
  my ($f, $rel) = @_;
  my $t = { at => $f->{at}, why => undef, shown => '' };
  enter($t, $rel, '');
  return $t->{at};
}

# Adds alternatives to a folder, leaving out those it has. Past $MAX_ALTS, the text has too
# many ways to go for the folder to be read at all.
sub dirs_add {
  my ($d, $more) = @_;
  my (%seen, @keep);
  for my $f (@{$d->{alts}}, @$more) {
    my $k = join "\n", defined $f->{why} ? "?$f->{why}" : "=$f->{at}", defined $f->{prev} ? $f->{prev} : '',
      map { defined $_->{why} ? '?' : $_->{at} } @{$f->{stack} || []};
    push @keep, $f unless $seen{$k}++;
  }
  @keep = ({ at => '/', why => 'it changes folder under more conditions than can be followed', shown => '' }) if @keep > $MAX_ALTS;
  $d->{alts} = \@keep;
}

sub enter {
  my ($f, $to, $shown) = @_;
  $to = shell_path($to);
  if ($to =~ m{^/}) { $f->{at} = '/'; $f->{why} = undef }
  return if defined $f->{why};
  for my $part (split m{/+}, $to) {
    next if $part eq '' || $part eq '.';
    if ($part eq '..') {
      my $i = rindex($f->{at}, '/');
      $f->{at} = $i > 0 ? substr($f->{at}, 0, $i) : '/';
    } else {
      $f->{at} .= $f->{at} eq '/' ? $part : "/$part";
    }
  }
  $f->{shown} = $shown;
}

# The top folder of the repo a folder is in, asked of git once for each folder.
sub top_of {
  my ($here) = @_;
  $TOP{$here} = shell_path(git_out('-C', $here, 'rev-parse', '--show-toplevel')) unless exists $TOP{$here};
  return $TOP{$here};
}

# The kept folder a word goes on from, when it does so from a given place in its text and
# nothing else in it is unreadable.
sub base_of {
  my ($w, $cut) = @_;
  my $b = $w->{base};
  return $b && $b->{at} == $cut && @{$w->{gaps}} == 1 ? $b : undef;
}

# The folders a kept folder stands for, seen from one alternative: { at } or { why } each.
sub starts {
  my ($b, $f, $shown) = @_;
  # What mktemp makes is there only once the command runs: it gets a name no folder has.
  my @from = $b->{old} ? (defined $f->{prev} ? { at => $f->{prev} } : { why => "it goes back to a folder that cannot be read ($shown)" })
           : $b->{temp} ? { at => "/<what mktemp makes, $b->{id}>" }
           : $MARK{$b->{id}} ? @{$MARK{$b->{id}}{alts}}
           : ({ why => "it names the folder through a shell variable ($shown)" });
  my @to;
  for my $m (@from) {
    my $s = { at => $m->{at}, why => $m->{why} };
    if ($b->{top} && !defined $s->{why}) {
      my $top = -d $s->{at} ? top_of($s->{at}) : undef;
      if (defined $top && $top =~ m{^/}) { $s->{at} = $top }
      else { $s->{why} = "it names the folder as the top of a repo that cannot be read from here ($shown)" }
    }
    push @to, $s;
  }
  return @to;
}

# The full name of the file or folder a word stands for, seen from one alternative: a word
# that can be read off, or one that goes on from a kept folder. Nothing when it cannot be told.
sub spot {
  my ($f, $w) = @_;
  return path_from($f, $w->{text}) if $w->{dyn} eq '';
  my $b = base_of($w, 0);
  return unless $b;
  my ($s) = starts($b, $f, '');
  return if !$s || defined $s->{why};
  (my $rest = $w->{text}) =~ s{^/+}{};
  return path_from({ at => $s->{at} }, $rest);
}

# The words a word may stand for when its one unreadable part is a loop's variable and the
# loop's list can be read off: one for each word of the list. None when it cannot.
sub spread {
  my ($w) = @_;
  return unless $w->{loops} && @{$w->{loops}} == 1 && @{$w->{gaps}} == 1 && $w->{loops}[0][0] == 0;
  my @list = @{$w->{loops}[0][1]{words}};
  return if !@list || @list > 12 || grep { $_->{dyn} ne '' || (!$_->{q} && $_->{text} =~ /[*?\[{]/) } @list;
  my $at = $w->{gaps}[0][0];
  return map { { text => substr($w->{text}, 0, $at) . $_->{text} . substr($w->{text}, $at), dyn => '', q => 1, raw => raw($w) } } @list;
}

# Moves one alternative to the folder a word names. $real: the name is followed the way a
# program follows it (git -C, env -C), where `..` after a link leaves the folder the link
# points to; `cd` leaves the link itself.
sub go1 {
  my ($f, $what, $w, $real) = @_;
  my $shown = "$what " . brief(raw($w));
  if ($w->{dyn} ne '') { $f->{why} = "it names the folder through a shell variable ($shown)"; return }
  my $to = shell_path($w->{text});
  if ($to =~ /\{\}/) { $f->{why} = "it names the folder by a placeholder that find or xargs fills in ($shown)"; return }
  if (!$real && $to =~ m{(?:^|/)\.\.(?:/|\z)} && !defined $f->{why}) {
    # `cd` looks at the folder each `..` leaves: where that one is not there, and the command
    # does not make it, the `cd` fails.
    my $t = { at => $f->{at}, why => undef, shown => '' };
    $t->{at} = '/' if $to =~ m{^/};
    for my $part (split m{/+}, $to) {
      next if $part eq '' || $part eq '.';
      if ($part eq '..' && !-d $t->{at} && !$NEWDIR{$t->{at}}) { $f->{shaky} = 1; last }
      enter($t, $part, '');
    }
  }
  if ($real && $to =~ m{(?:^|/)\.\.(?:/|\z)} && !defined $f->{why}) {
    my $path = $to =~ m{^/} ? $to : "$f->{at}/$to";
    require Cwd;
    my $phys = -d $path ? Cwd::realpath($path) : undef;
    if (defined $phys) { $f->{at} = $phys; $f->{shown} = $shown; return }
  }
  enter($f, $to, $shown);
}

# Moves a folder to where a word names: every alternative, and more of them when the word
# stands for several folders (a kept folder that was itself one of several, a loop's list).
# $each, when given, is called with each new alternative and the one it came from.
sub go {
  my ($d, $what, $w, $real, $each) = @_;
  my $shown = "$what " . brief(raw($w));
  my $b = base_of($w, 0);
  my @all = !$b && $w->{dyn} ne '' ? spread($w) : ();
  my @new;
  for my $f (@{$d->{alts}}) {
    my @made;
    if ($b) {
      (my $rest = $w->{text}) =~ s{^/+}{};
      for my $s (starts($b, $f, $shown)) {
        my $to = alt_copy($f);
        @$to{qw(at why shown)} = (defined $s->{at} ? $s->{at} : $f->{at}, $s->{why}, $shown);
        enter($to, $rest, $shown) unless defined $to->{why};
        push @made, $to;
      }
    }
    else {
      for my $v (@all ? @all : $w) {
        my $to = alt_copy($f);
        go1($to, $what, $v, $real);
        push @made, $to;
      }
    }
    if ($each) { $each->($_, $f) for @made }
    push @new, @made;
  }
  $d->{alts} = \@new;
  dirs_add($d, []);
}

# `cd`, `pushd` and `popd`. Each leaves the folder it came from behind as the one `cd -` and
# $OLDPWD go back to; pushd also leaves it on a stack, and popd goes back to the one on top;
# with nothing there the shell says so and stays where it is.
sub change_dir {
  my ($d, $name, @args) = @_;
  my $all = sub { my ($why) = @_; $_->{why} = $why for @{$d->{alts}}; dirs_add($d, []) };
  my $links = 0;
  while (@args && !$args[0]{q} && $args[0]{dyn} eq '' && $args[0]{text} =~ /^(?:-[LPe@]+|--)$/) {
    $links = 1 if $args[0]{text} =~ /P/;
    shift @args;
  }
  if ($name eq 'cd' && @args && $args[0]{dyn} eq '' && $args[0]{text} eq '-') {
    @args = ({ text => '', dyn => '$OLDPWD', q => 0, gaps => [[0, '$OLDPWD']], base => { old => 1, at => 0 }, raw => '-' });
  }
  if (@args && $args[0]{dyn} eq '' && $args[0]{text} =~ /^[-+]\d*$/) { $all->("it changes folder with $name $args[0]{text}"); return }
  my $left = sub { my ($f) = @_; return defined $f->{why} ? undef : $f->{at} };
  if ($name eq 'popd' || ($name eq 'pushd' && !@args)) {
    for my $f (@{$d->{alts}}) {
      my $back = pop @{$f->{stack} ||= []};
      next unless $back;
      push @{$f->{stack}}, { at => $f->{at}, why => $f->{why} } if $name eq 'pushd';
      @$f{qw(prev at why shown)} = ($left->($f), $back->{at}, $back->{why}, $name);
    }
    dirs_add($d, []);
    return;
  }
  if (!@args) {
    for my $f (@{$d->{alts}}) {
      $f->{prev} = $left->($f);
      enter($f, defined $ENV{HOME} ? $ENV{HOME} : '/', 'cd');
    }
    dirs_add($d, []);
    return;
  }
  go($d, $name, $args[0], 0, sub {
    my ($to, $f) = @_;
    $to->{prev} = $left->($f);
    return unless $name eq 'pushd';
    push @{$to->{stack}}, { at => $f->{at}, why => $f->{why} };
    # Past 64 folders left behind, the stack is not followed, and not kept either.
    if (@{$to->{stack}} > 64) { $to->{why} = 'it changes folder with pushd more often than can be followed'; $to->{stack} = [] }
  });
  return unless $links;
  # cd -P goes to the folder a link points to, so `..` after it leaves that folder.
  require Cwd;
  for my $f (@{$d->{alts}}) {
    next if defined $f->{why} || !-d $f->{at};
    my $phys = Cwd::realpath($f->{at});
    $f->{at} = $phys if defined $phys;
  }
  dirs_add($d, []);
}

# The folder one alternative ends in, when it is there; otherwise why it cannot be read.
sub resolve {
  my ($f) = @_;
  return (undef, $f->{why}) if defined $f->{why};
  return ($f->{at}, undef) if -d $f->{at};
  return (undef, $f->{shown} eq '' ? "its folder, $f->{at}, is not there" : "it names a folder that is not there ($f->{shown})");
}

# The folder a background session keeps its scratch files in, which its shell knows as
# $CLAUDE_JOB_DIR: as the environment names it, else the one under the config folder that is
# named by the first eight characters of the session's id, when it is there.
sub job_dir {
  my ($in) = @_;
  my ($job, $config) = map { shell_path($ENV{$_}) } qw(CLAUDE_JOB_DIR CLAUDE_CONFIG_DIR);
  return $job if defined $job && $job =~ m{^/};
  my $id = ref $in eq 'HASH' ? $in->{session_id} : undef;
  return unless defined $id && !ref $id && $id =~ /^([0-9a-f]{8})-/;
  my $short = $1;
  my $root = defined $config && $config =~ m{^/} ? $config
    : defined $ENV{HOME} ? "$ENV{HOME}/.claude" : '';
  return $root ne '' && -d "$root/jobs/$short" ? "$root/jobs/$short" : undef;
}

# The folder a session stands in, as the place every command starts from.
sub session_folder {
  my ($dir) = @_;
  $dir = shell_path($dir) unless ref $dir;
  if (!defined $dir || ref $dir || $dir !~ m{^/}) { require Cwd; $dir = Cwd::getcwd() }
  my $f = { at => '/', why => undef, shown => '' };
  enter($f, $dir, '');
  return { alts => [$f] };
}

# --- the walk

my %SHELL = map { $_ => 1 } qw(bash sh zsh dash ksh ash);
my %FAR = map { $_ => 1 } qw(ssh tmux screen su docker podman kubectl);    # what follows runs on another machine or in another session
my %OTHER_SHELL = map { $_ => 1 } qw(powershell pwsh cmd wsl);             # what follows is run by a shell whose language is not read here
my %TAKES_SCRIPT = map { $_ => 1 } qw(watch parallel);                     # a quoted word after one of these is a script
my %ONLY_TEXT = map { $_ => 1 } qw(echo printf man which type whatis help :);   # what follows is printed, looked up or dropped, not run
my %BEFORE = map { $_ => 1 } qw(timeout nohup nice env sudo command exec time stdbuf caffeinate);   # what follows one of these is the command it runs

# What a walk carries: dir, the folder; env, the environment names it follows, each with the
# word that set it; fn, the functions defined so far; wrote, the text of each file the
# command itself has written, by name. A shell of its own gets copies of the first two, and
# what the command that starts it puts in its environment.
sub state_new { return { dir => $_[0], env => {}, fn => {}, wrote => {} } }

sub state_copy {
  my ($st, $fresh, $env) = @_;
  return { dir => dirs_copy($st->{dir}), env => { %{$st->{env}}, %{$env || {}} }, fn => $fresh ? {} : $st->{fn}, wrote => $st->{wrote} };
}

# A file's name as a key: however its path is spelled, `./`, `//` and `name/..` left out.
sub key {
  my $t = shell_path($_[0]);
  my @out;
  for my $part (split m{/+}, $t) {
    next if $part eq '' || $part eq '.';
    if ($part eq '..' && @out && $out[-1] ne '..') { pop @out; next }
    push @out, $part;
  }
  return ($t =~ m{^/} ? '/' : '') . join('/', @out);
}

# Inside a function, "$1" to "$9" stand for the words it was called with: a word whose one
# unreadable part is such a name is that word, as far as the call writes it out.
sub bound {
  my ($w) = @_;
  return $w unless @CALL && $w->{dyn} ne '' && $w->{gaps} && @{$w->{gaps}} == 1 && $w->{gaps}[0][1] =~ /^\$\{([1-9])\}$/;
  my $arg = $CALL[$1 - 1];
  return $w unless $arg;
  return $arg if $w->{text} eq '';
  return $w if $arg->{dyn} ne '';
  my $at = $w->{gaps}[0][0];
  return { text => substr($w->{text}, 0, $at) . $arg->{text} . substr($w->{text}, $at), dyn => '', q => 1, raw => raw($w) };
}

# Inside a function, the words it was called with stand where "$@" and $* are written, as far
# as the call wrote them out: each of them for "$@", all in one word for "$*", and from the
# Nth on for "${@:N}". A `shift` that runs for certain takes its words away first; one that
# may or may not have run leaves them all, the word it may have shifted away among them.
sub filled_in {
  my @out;
  for my $w (@_) {
    my $r = @CALLED && $w->{dyn} ne '' ? raw($w) : '';
    if ($r =~ /^("?)\$(?:([@*])|\{([@*])(?::(\d+)(?::(\d+))?)?\})"?$/) {
      my ($quoted, $which, $from, $count) = ($1, defined $2 ? $2 : $3, $4, $5);
      my @all = @CALLED;
      @all = @all[$from - 1 .. $#all] if $from;
      $#all = $count - 1 if defined $count && $count < @all;
      if ($quoted && $which eq '*') {
        my $one = joined(' ', @all);
        $one->{from} = [@all];
        push @out, $one;
      }
      else { push @out, @all }
    }
    else { push @out, bound($w) }
  }
  return @out;
}

# The names a file a command writes, or runs, goes by: its full path from each folder the
# command may be in, then the name as written, so that it is found again from another folder
# or under another spelling. A name that goes on from a kept folder ("$PWD/x.sh", a folder
# mktemp made) goes by the path that stands for, too; any other name with an unreadable part
# goes by how it is written.
sub fkeys {
  my ($w, $st) = @_;
  $w = bound($w);
  if ($w->{dyn} ne '') {
    my @at = base_of($w, 0) ? grep { defined } map { spot($_, $w) } grep { !defined $_->{why} } @{$st->{dir}{alts}} : ();
    return ((map { key($_) } @at), '?' . (code_of($w))[0]);
  }
  my $t = shell_path($w->{text});
  return (key($t)) if $t =~ m{^/};
  return ((map { key(path_from($_, $t)) } grep { !defined $_->{why} } @{$st->{dir}{alts}}), key($t));
}

sub wrote_get {
  my ($w, $st) = @_;
  for my $k (fkeys($w, $st)) { return $st->{wrote}{$k} if $st->{wrote}{$k} }
  return;
}

sub wrote_set {
  my ($w, $st, $p) = @_;
  $st->{wrote}{$_} = $p for fkeys($w, $st);
}

# What a command prints, when its own text says so: a heredoc or a here-string it is given,
# the words of an echo or a printf, the files it wrote earlier when it is `cat`, and for a
# group what each command in it prints, line after line.
sub printed {
  my ($n, $st) = @_;
  if (my $in = $n->{group} || $n->{brace}) {
    my @lines = grep { $_ } map { printed($_, $st) } @$in;
    return @lines ? joined("\n", @lines) : undef;
  }
  for my $r (@{$n->{redirs}}) {
    return $r->{here} if $r->{here};
    return $r->{word} if $r->{op} eq '<<<';
  }
  my @w = @{$n->{words} || []};
  # With no command, or with `cat` alone, a file redirected in is what it prints: known when
  # the command itself wrote that file.
  if (!@w || (@w == 1 && base($w[0]) eq 'cat')) {
    for my $r (@{$n->{redirs}}) {
      next unless $r->{op} eq '<';
      my $held = wrote_get($r->{word}, $st);
      return $held if $held;
    }
  }
  return unless @w > 1;
  my $name = base(shift @w);
  if ($name eq 'cat') {
    # The files among them that the command itself wrote: what they hold is known.
    my @held = grep { $_ } map { scalar wrote_get($_, $st) } grep { $_->{dyn} ne '' || $_->{text} !~ /^-/ } @w;
    return unless @held;
    return joined("\n", @held);
  }
  return joined(' ', @w) if $name eq 'echo';
  return unless $name eq 'printf';
  # printf prints its first word, with \n and \t as a line end and a tab. With one %s in it,
  # it prints it once for each of the words after, that word in the %s's place.
  my $form = shift @w;
  return joined(' ', $form, @w) if $form->{gaps};
  (my $text = $form->{text}) =~ s/\\n/\n/g;
  $text =~ s/\\t/\t/g;
  my @at = $text =~ /%[sb]/g;
  return joined('', $text) if $text !~ /%/;
  return joined(' ', $text, @w) if @at != 1 || $text =~ /%[^sb%]/;
  my ($pre, $post) = split /%[sb]/, $text, 2;
  return joined('', map { ($pre, $_, $post) } @w ? @w : '');
}

# Reads `git` and its own options from the words after it. Returns the index of the
# subcommand, the words given to -C, why the repo cannot be read, if it cannot, and the words
# given to -c.
sub git_at {
  my ($w, $i) = @_;
  my (@c, @cfg, $why);
  for ($i++; $i < @$w; $i++) {
    next if $w->[$i]{dyn} ne '';
    my $t = $w->[$i]{text};
    if ($t eq '-C') { $i++; push @c, $w->[$i] if $i < @$w; next }
    if ($t eq '-c') { $i++; push @cfg, $w->[$i] if $i < @$w; next }
    if ($t eq '--git-dir') { $why = 'it names the repo with --git-dir'; $i++; next }
    if ($t =~ /^--git-dir=/) { $why = 'it names the repo with --git-dir'; next }
    if ($t =~ /^--config-env(?:=|\z)/) { $why ||= 'it gives git a setting through --config-env'; $i++ if $t eq '--config-env'; next }
    if ($t =~ /^--(?:work-tree|namespace|super-prefix|attr-source)$/) { $i++; next }
    next if $t =~ /^-/;
    return ($i, \@c, $why, \@cfg);
  }
  return (undef, \@c, $why, \@cfg);
}

# Whether a `gh api` call can change anything: a method other than GET (the last one named
# stands), or, with no method given, a field or a body, which makes gh send a POST.
sub api_writes {
  my ($w) = @_;
  my $method;
  for my $i (0 .. $#$w) {
    my $t = $w->[$i]{text};
    if ($t =~ /^(?:-X|--method)$/ && $i < $#$w) { $method = lc $w->[$i + 1]{text} }
    elsif ($t =~ /^(?:-X|--method=)(.+)$/s) { $method = lc $1 }
  }
  return $method ne 'get' if defined $method;
  return scalar grep { $_->{text} =~ /^(?:-[fF]|--field|--raw-field|--input)/ } @$w;
}

# A script handed to a shell is read as commands of its own. $how says which shell runs it:
# 'same', the one it is written in (eval, source), so what it changes stays changed; 'copy',
# one that starts as that shell stands, its functions too (a trap); otherwise a new one, which
# is given $env on top of what the shell exports.
sub script {
  my ($w, $st, $ctx, $how, $env) = @_;
  $how ||= '';
  if (!exists $w->{nodes}) {
    my ($code, $at) = code_of($w);
    # What the shell it is written in runs is always read: a `cd` there moves what follows,
    # and a trap may be nothing but the name of a function.
    $w->{nodes} = $how eq 'same' || $how eq 'copy' || $WANT->($code) ? parse($code, $at) : undef;
  }
  return unless $w->{nodes};
  local $level = $level + 1;
  die "deep\n" if $level > 50;
  # A shell of its own is given words of its own: those of a function calling it are not its.
  local @CALL = $how eq 'same' || $how eq 'copy' ? @CALL : ();
  local @CALLED = $how eq 'same' || $how eq 'copy' ? @CALLED : ();
  my $mark = @HANDED;
  run($w->{nodes}, $how eq 'same' ? $st : state_copy($st, $how ne 'copy', $env), $ctx);
  # A git or gh that a script made of several words ran is those words' own.
  push @HANDED, map { "$_" } @{$w->{from}} if $w->{from} && @HANDED > $mark;
}

# The same for a script a command is given on standard input: by a heredoc, a here-string, or
# a file the command wrote earlier.
sub fed {
  my ($n, $st, $ctx, $how, $env) = @_;
  for my $r (@{$n->{redirs}}) {
    script($r->{here}, $st, $ctx, $how, $env) if $r->{here};
    script($r->{word}, $st, $ctx, $how, $env) if $r->{op} eq '<<<';
    next unless $r->{op} eq '<';
    my $held = wrote_get($r->{word}, $st);
    script($held, $st, $ctx, $how, $env) if $held;
  }
}

# Keeps the folder right across if, case and loops. Every branch of an `if` starts where its
# test left the shell, and every arm of a `case` where the case began; past `fi`, `esac` or
# `done` the shell may be where any branch ended, or, with no `else`, where none ran.
sub shape {
  my ($d, $open, $kw) = @_;
  for my $k (@$kw) {
    if ($k eq 'if' || $k eq 'loop') { push @$open, { ends => [], kind => $k }; next }
    if ($k eq 'case') { push @$open, { ends => [], kind => $k, start => dirs_copy($d) }; next }
    next unless @$open;
    my $f = $open->[-1];
    if ($k eq 'then' || $k eq 'do') { $f->{start} = dirs_copy($d) }
    elsif ($k eq 'elif' || $k eq 'else' || $k eq 'arm') {
      next unless $f->{start};
      push @{$f->{ends}}, @{$d->{alts}} if $k ne 'arm' || $f->{armed}++;
      $f->{whole} = 1 if $k eq 'else';
      $d->{alts} = dirs_copy($f->{start})->{alts};
    }
    else {
      pop @$open;
      dirs_add($d, [@{$f->{ends}}, $f->{whole} ? () : @{$f->{start}{alts}}]) if $f->{start};
    }
  }
}

# Whether a node is a `cd`, a `pushd` or a `popd`.
sub moves {
  my @v = @{$_[0]{words} || []};
  shift @v if @v > 1 && base($v[0]) =~ /^(?:builtin|command)$/;
  return @v && base($v[0]) =~ /^(?:cd|pushd|popd)$/ ? 1 : 0;
}

# The command a node ends with: its own, or the last one of a group in braces. `exit` and
# `return` end the shell or the function; `continue` and `break` the round of a loop.
sub closing {
  my ($n) = @_;
  if ($n->{brace}) {
    my ($last) = grep { $_->{brace} || @{$_->{words} || []} } reverse @{$n->{brace}};
    return $last ? closing($last) : '';
  }
  my @v = @{$n->{words} || []};
  return @v && $v[0]{dyn} eq '' ? $v[0]{text} : '';
}

# Whether a function runs the words it is given as a command: "$@", $* or "$1" stands where a
# command starts, alone or behind a word that runs what follows it (command, exec, eval); or
# the function hands them on in that place to another function that does, runs them through a
# variable it gave one of them to (cmd=$1; "$cmd" "$@"), or gives them to a shell as its
# script (sh -c "$*"). 1 when it does; 2 when it runs them as a script (eval, sh -c), where a
# quoted word among them is commands of its own; 0 when it does not.
my $ARG = qr/\$(?:[@*1-9]|\{[@*1-9][^}]*\})/;      # one of the words a function is given, as written in its body
our ($asking, $cut) = (0, 0);

sub runs_args {
  my ($fn) = @_;
  my $defs = keys %DEFS;
  return $fn->{runs}[1] if $fn->{runs} && $fn->{runs}[0] == $defs;
  # A function that comes back to itself through the ones it calls: what was worked out on
  # the way holds for this call only.
  if ($fn->{asked}) { $cut = 1; return 0 }
  $cut = 0 unless $asking;
  local $asking = 1;
  local $fn->{asked} = 1;
  my $body = $fn->{brace} || $fn->{group} || [];
  my %held;
  args_held($body, \%held, 0);
  my $r = args_run($body, 0, \%held);
  $fn->{runs} = [$defs, $r] unless $cut;
  return $r;
}

# The variables a function's body gives one of the words it was called with.
sub args_held {
  my ($nodes, $held, $depth) = @_;
  return if $depth > 20;
  for my $n (@$nodes) {
    if (my $in = $n->{group} || $n->{brace}) { args_held($in, $held, $depth + 1); next }
    for my $a (@{$n->{assigns} || []}, grep { defined $_->{name} } @{$n->{words} || []}) {
      my $r = raw($a);
      # An array's words stand after its name, in parentheses.
      $r .= $1 if $a->{arr} && $a->{of} && substr(${$a->{of}}, $a->{to}, 512) =~ /^(\([^)]*\))/;
      $held->{$a->{name}} = 1 if $r =~ /=.*$ARG/s;
    }
  }
}

sub args_run {
  my ($nodes, $depth, $held) = @_;
  return 0 if $depth > 20;
  my $found = 0;
  for my $n (@$nodes) {
    if (my $in = $n->{group} || $n->{brace}) {
      my $r = args_run($in, $depth + 1, $held);
      return 2 if $r == 2;
      $found ||= $r;
      next;
    }
    my @w = @{$n->{words} || []};
    my $eval = 0;
    while (@w && $w[0]{dyn} eq '' && ($BEFORE{base($w[0])} || $w[0]{text} =~ /^(?:eval|builtin|-.*|\d+[smhd]?)$/)) {
      $eval = 1 if $w[0]{text} eq 'eval';
      shift @w;
    }
    if (@w) {
      my $r = raw($w[0]);
      my $runs = 0;
      if ($r =~ /^"?\$(?:[@*1]|\{[@*1][^}]*\})"?$/) { $runs = 1 }
      elsif ($r =~ /^"?\$\{?([A-Za-z_][A-Za-z0-9_]*)(?:\[[@*]\])?\}?"?$/ && $held->{$1}) { $runs = 1 }
      elsif ($w[0]{dyn} eq '' && @w > 1 && $DEFS{$w[0]{text}} && raw($w[1]) =~ /^"?$ARG"?$/) { $runs = runs_args($DEFS{$w[0]{text}}) }
      elsif ($SHELL{prog($w[0])}) {
        my ($c) = grep { $w[$_]{dyn} eq '' && !$w[$_]{q} && $w[$_]{text} =~ /^-[A-Za-z]*c[A-Za-z]*$/ } 1 .. $#w - 1;
        $runs = 2 if defined $c && (raw($w[$c + 1]) =~ $ARG || (raw($w[$c + 1]) =~ /\$\{?([A-Za-z_][A-Za-z0-9_]*)/ && $held->{$1}));
      }
      return 2 if $runs == 2 || ($runs && $eval);
      $found ||= $runs;
    }
    for my $x (@{$n->{words} || []}, @{$n->{assigns} || []}) {
      for my $in (@{$x->{subs} || []}) {
        my $r = args_run($in, $depth + 1, $held);
        return 2 if $r == 2;
        $found ||= $r;
      }
    }
  }
  return $found;
}

# $ctx: why the folder cannot be read for anything in these nodes, or ''. $base: how many
# loops the shell that runs these nodes is started in; one started inside a loop starts anew
# each round, so no round of that loop begins where its last one ended.
sub run {
  my ($nodes, $st, $ctx, $base) = @_;
  # How many commands each pipeline holds. A node that is keywords and nothing else is none.
  my %piped;
  for my $i (0 .. $#$nodes) {
    my $m = $nodes->[$i];
    my $block = $m->{group} || $m->{brace};
    next unless $block || @{$m->{words}} || @{$m->{assigns}} || @{$m->{redirs}} || $m->{list};
    # Redirections written after a group belong to the group: they are no command of their own.
    my $prior = $i ? $nodes->[$i - 1] : undef;
    next if !$block && $prior && ($prior->{group} || $prior->{brace}) && $prior->{pipe} == $m->{pipe}
      && !@{$m->{words}} && !@{$m->{assigns}} && !$m->{list};
    $piped{$m->{pipe}}++;
  }
  # What is redirected into an if, a loop or a case, written after the word that closes it, is
  # what a command inside it reads.
  my %fed;
  if (grep { $_->{kw} && @{$_->{redirs} || []} } @$nodes) {
    my (@from, $added);
    for my $i (0 .. $#$nodes) {
      my $m = $nodes->[$i];
      for my $k (@{$m->{kw} || []}) {
        if ($k =~ /^(?:if|loop|case)$/) { push @from, $i; next }
        next unless $k =~ /^(?:fi|done|esac)$/;
        my $start = pop @from;
        next unless defined $start && grep { $_->{op} =~ /^</ } @{$m->{redirs}};
        next if ($added += $i - $start) > 100_000;
        push @{$fed{$_}}, $m for $start .. $i - 1;
      }
    }
  }
  my (@line, $pipe, $pend, @open);
  my @fell;           # where the shell may stand once something in the && / || chain being read has failed
  # Adds folders to those, each once; past what can be followed they stand for "cannot tell".
  my $fell_add = sub {
    my $all = { alts => [@fell] };
    dirs_add($all, [map { alt_copy($_) } @{$_[0]{alts}}]);
    @fell = @{$all->{alts}};
  };
  my $cd_at = -1;     # the last node that was a `cd` of this shell's own
  my $cd_from;        # where the shell stood before that `cd`
  my $inloop = $base || 0;
  # Whether a node is the last command of a pipeline of several: under zsh that one runs in
  # the shell itself.
  my $last_of = sub {
    my $m = $nodes->[$_[0]];
    return 0 if $m->{bg} || ($piped{$m->{pipe}} || 0) <= 1;
    for my $j ($_[0] + 1 .. $#$nodes) {
      my $x = $nodes->[$j];
      last if $x->{pipe} != $m->{pipe};
      return 0 if $x->{group} || $x->{brace} || @{$x->{words}} || @{$x->{assigns}} || $x->{list};
    }
    return 1;
  };
  for my $idx (0 .. $#$nodes) {
    my $n = $nodes->[$idx];
    die "deep\n" if ++$STEPS > $MAX_STEPS;
    @fell = () if $n->{after} eq '';
    # Where the chain stands if nothing in it has failed: a `cd` behind || does not start there.
    my $reached = $n->{after} eq '||' ? dirs_copy($st->{dir}) : undef;
    # Any other command behind || runs where a `cd` before it in the chain may have failed, and
    # what follows runs there too, unless that command ends the shell. After `continue` or
    # `break` the rest of the loop's commands do not run: the folder counts once the loop is over.
    if ($n->{after} eq '||' && @fell && !moves($n) && closing($n) !~ /^(?:exit|return)$/) {
      my @more = map { alt_copy($_) } @fell;
      my ($loop) = grep { $_->{kind} eq 'loop' } reverse @open;
      if ($loop && closing($n) =~ /^(?:continue|break)$/) { push @{$loop->{ends}}, @more }
      else { dirs_add($st->{dir}, \@more) }
    }
    # What moved the folder under a condition holds for the rest of its && chain. Past that,
    # the command may be in either folder. $skipped: the folders it is in where that did not run.
    my $skipped = $pend ? [map { alt_copy($_) } @$pend] : [];
    if ($pend && $n->{after} ne '&&') { dirs_add($st->{dir}, $pend); $pend = undef }
    # Nothing stands before it in its chain but a `cd` into a folder that is there: that does
    # not fail, so what is written behind its || does not run.
    my $dead = $n->{after} eq '||' && !@fell && !@$skipped && $cd_at == $idx - 1;
    shape($st->{dir}, \@open, $n->{kw}) if $n->{kw};
    # For a guard that asks ($TRACK): the folders each command runs in are kept on it.
    $n->{ran} = dirs_light($st->{dir}) if $TRACK;
    # Each part of a pipeline, and anything sent to the background, runs in a shell of its
    # own, so a `cd` there moves nothing after it.
    my $alone = ($piped{$n->{pipe}} || 0) <= 1 && !$n->{bg};
    # What this node may have moved, weighed by how it is joined to what came before: behind
    # ||, what follows may run without it, so both folders stand at once; behind &&, or where
    # it may have failed, the folder before comes back once the && chain ends.
    my $weigh = sub {
      my ($before, $unsure) = @_;
      if ($n->{after} eq '||') { dirs_add($st->{dir}, $before->{alts}) }
      elsif ($n->{after} eq '&&' || $unsure) {
        my $kept = { alts => [@{$pend || []}] };
        dirs_add($kept, $before->{alts});
        $pend = $kept->{alts};
      }
    };
    if ($n->{loop} > $inloop) {
      # A loop's second round starts where its first one ended: the folders its own `cd`s
      # lead to are folders its commands may run in.
      my $d = dirs_copy($st->{dir});
      my $moved = 0;
      for my $j ($idx .. $#$nodes) {
        my $m = $nodes->[$j];
        last if $m->{loop} < $n->{loop};
        my @v = @{$m->{words} || []};
        shift @v if @v > 1 && base($v[0]) =~ /^(?:builtin|command)$/;
        next unless @v && base($v[0]) =~ /^(?:cd|pushd|popd)$/ && ($piped{$m->{pipe}} || 0) <= 1 && !$m->{bg};
        change_dir($d, base($v[0]), @v[1 .. $#v]);
        $moved = 1;
      }
      dirs_add($st->{dir}, $d->{alts}) if $moved;
    }
    $inloop = $n->{loop};
    @line = () if !defined $pipe || $pipe != $n->{pipe};
    $pipe = $n->{pipe};
    my $nb = @line;
    push @line, $n;

    if (defined $n->{def}) { $st->{fn}{$n->{def}} = $DEFS{$n->{def}} = $n; next }
    local @OUTER = (@OUTER, @{$fed{$idx}}) if $fed{$idx};
    # What the commands before a group in its pipeline print is what a command inside it reads,
    # and so is what is redirected into it: written after it, that is a node of its own.
    if ($n->{group} || $n->{brace}) {
      my $next = $idx < $#$nodes ? $nodes->[$idx + 1] : undef;
      my $into = $next && $next->{pipe} == $n->{pipe} && !$next->{group} && !$next->{brace} && !@{$next->{words}} && !@{$next->{assigns}} && !$next->{list} ? $next : undef;
      push @OUTER, @line[0 .. $nb - 1], $into ? $into : () if $nb || $into;
    }
    if ($n->{group}) {
      # What a shell of its own shifts away is still there once it ends.
      local @CALLED = @CALLED;
      local @CALL = @CALL;
      local $UNSURE = 0;
      run($n->{group}, state_copy($st), $ctx, $n->{loop});
      next;
    }
    if ($n->{brace}) {
      if ($alone && $dead) {
        # It does not run. What it holds is read all the same, from where it would start had
        # the `cd` failed, and moves nothing that follows.
        my $in = state_copy($st);
        $in->{dir} = dirs_copy($cd_from) if $cd_from;
        run($n->{brace}, $in, $ctx, $n->{loop});
      }
      elsif ($alone) {
        my $before = dirs_copy($st->{dir});
        # Inside an if, a loop or a case, or behind && or ||, what it holds may not run.
        local $UNSURE = $UNSURE || @open > 0 || $n->{after} ne '';
        run($n->{brace}, $st, $ctx);
        # A group that failed may have failed before it moved the shell.
        $fell_add->($before);
        $weigh->($before, 0) if $n->{after} ne '';
      }
      else {
        my $in = state_copy($st);
        run($n->{brace}, $in, $ctx, $n->{loop});
        # Last in its pipeline, it runs in the shell itself under zsh: where it went may count.
        dirs_add($st->{dir}, $in->{dir}{alts}) if $last_of->($idx);
      }
      next;
    }
    for my $w (@{$n->{assigns}}, @{$n->{words}}, @{$n->{list} || []}, map { ($_->{word}, $_->{here} ? $_->{here} : ()) } @{$n->{redirs}}) {
      # A folder kept here ($(pwd), $PWD) is the one the shell is in at this point.
      if ($w->{marks}) { $MARK{$_} = dirs_light($st->{dir}) for @{$w->{marks}} }
      next unless $w->{subs};
      run($_, state_copy($st), $ctx, $n->{loop}) for @{$w->{subs}};
    }
    my @w = @{$n->{words}};
    @w = filled_in(@w) if @CALLED || @CALL;

    # What it prints is kept under the name of each file it is written to, a line added with
    # >> coming after what the file held: run later in the same command, that file is this text.
    my @to = grep { $_->{op} =~ /^&?>/ && $_->{op} ne '>&' } @{$n->{redirs}};
    my @tee = @w && base($w[0]) eq 'tee' ? grep { $_->{dyn} ne '' || $_->{text} !~ /^-/ } @w[1 .. $#w] : ();
    if (@to || @tee) {
      my $p = printed($n, $st);
      $p = printed($line[$nb - 1], $st) if !$p && $nb && @w && base($w[0]) =~ /^(?:tee|cat)$/;
      if ($p) {
        for my $r (@to) {
          my $old = $r->{op} =~ />>/ ? wrote_get($r->{word}, $st) : undef;
          wrote_set($r->{word}, $st, $old ? joined("\n", $old, $p) : $p);
        }
        wrote_set($_, $st, $p) for @tee;
      }
    }
    # A copy of a file the command wrote holds the same text: under the name it is copied to,
    # and, where that is a folder, under its own name there.
    if (@w > 2 && base($w[0]) =~ /^(?:cp|mv|install)$/) {
      my @g = grep { $_->{dyn} ne '' || $_->{text} !~ /^-/ } @w[1 .. $#w];
      my $to = pop @g;
      my @held = grep { $_->[1] } map { [$_, scalar wrote_get($_, $st)] } @g;
      for my $h (@held) {
        wrote_set($to, $st, $h->[1]) if @held == 1;
        my $own = base($h->[0]);
        wrote_set(joined('', $to, ($to->{text} =~ m{/\z} ? '' : '/'), $own), $st, $h->[1]) if $own ne '';
      }
    }
    if (!@w) {
      # A value given to a name the guard follows may be exported: it counts from here on.
      for my $a (@{$n->{assigns}}) { $st->{env}{$a->{name}} = $a if $a->{name} =~ $ENV_NAMES }
      next;
    }

    my %env = %{$st->{env}};
    for my $a (@{$n->{assigns}}) { $env{$a->{name}} = $a if $a->{name} =~ $ENV_NAMES }
    my $name = base($w[0]);
    next if $ONLY_TEXT{$name};
    if ($name =~ /^(?:builtin|command)$/ && @w > 1 && base($w[1]) =~ /^(?:cd|pushd|popd)$/) { shift @w; $name = base($w[0]) }
    if ($name =~ /^(?:cd|pushd|popd)$/) {
      if ($alone) {
        my $before = dirs_copy($st->{dir});
        # A folder that a clone or a worktree is to make is there only if that worked.
        # So is one that a `cd` reaches past a folder that is not there (shaky).
        my $unsure = sub { scalar grep { delete($_->{shaky}) || (!defined $_->{why} && $NEWDIR{$_->{at}} && ($NEWDIR{$_->{at}}{remotes} || defined $NEWDIR{$_->{at}}{of}) && !-d $_->{at}) } @{$_[0]{alts}} };
        if ($dead) { $st->{dir}{alts} = $reached->{alts} }
        elsif ($n->{after} eq '||') {
          # Behind ||, it runs only where what came before it failed. A `cd` that failed, or
          # did not run, left the shell where it was; any other command fails where the chain
          # then stands.
          my $from = { alts => [map { alt_copy($_) } @fell] };
          dirs_add($from, $skipped);
          dirs_add($from, dirs_copy($reached)->{alts}) unless $cd_at == $idx - 1 && @{$from->{alts}};
          my $failed = dirs_copy($from);
          change_dir($from, $name, @w[1 .. $#w]);
          $st->{dir}{alts} = $reached->{alts};
          dirs_add($st->{dir}, $from->{alts});
          dirs_add($st->{dir}, dirs_copy($failed)->{alts}) if $unsure->($from);
          @fell = @{$failed->{alts}};
        }
        else {
          change_dir($st->{dir}, $name, @w[1 .. $#w]);
          # A `cd` into a folder that is there, or that the command makes with mkdir, does
          # not fail; any other may, and then the shell stays where it was.
          $fell_add->($before) if grep { defined $_->{why} || !(-d $_->{at} || ($NEWDIR{$_->{at}} && !$NEWDIR{$_->{at}}{remotes} && !defined $NEWDIR{$_->{at}}{of})) } @{$st->{dir}{alts}};
          $weigh->($before, $unsure->($st->{dir}));
        }
        $cd_from = $before unless $dead;
        $cd_at = $idx;
      }
      elsif ($last_of->($idx)) {
        # The last command of a pipeline runs in the shell itself under zsh: its `cd` may count.
        my $maybe = dirs_copy($st->{dir});
        change_dir($maybe, $name, @w[1 .. $#w]);
        dirs_add($st->{dir}, $maybe->{alts});
      }
      next;
    }
    if ($name eq 'mkdir') {
      # A folder mkdir makes is there from here on.
      for my $x (grep { $_->{dyn} eq '' && $_->{text} !~ /^-/ } @w[1 .. $#w]) {
        $NEWDIR{path_from($_, $x->{text})} ||= {} for grep { !defined $_->{why} } @{$st->{dir}{alts}};
      }
    }
    if ($name =~ /^(?:export|declare|typeset|readonly|local)$/) {
      for my $x (@w[1 .. $#w]) { $st->{env}{$x->{name}} = $x if defined $x->{name} && $x->{name} =~ $ENV_NAMES }
      next;
    }
    # What runs in this very shell, and may move it: eval, a sourced file, a function, a trap.
    my $here = sub {
      my ($do) = @_;
      my $before = $alone && !$dead ? dirs_copy($st->{dir}) : undef;
      $do->($before ? 'same' : 'copy');
      return unless $before;
      # What failed may have failed before it moved the shell.
      $fell_add->($before);
      $weigh->($before, 0) if $n->{after} ne '';
    };
    if ($name eq 'eval') {
      if (@w > 1) {
        my $all = joined(' ', @w[1 .. $#w]);
        $all->{from} = [@w[1 .. $#w]];
        $here->(sub { script($all, $st, $ctx, $_[0]) });
      }
      next;
    }
    if ($name eq 'source' || $name eq '.') {
      # What is sourced: a file this command wrote, or what it reads on standard input.
      next unless @w > 1;
      my $held = wrote_get($w[1], $st);
      if ($held) { $here->(sub { script($held, $st, $ctx, $_[0]) }) }
      elsif ($w[1]{dyn} eq '' && $w[1]{text} =~ m{^(?:/dev/stdin|/dev/fd/0)$}) { $here->(sub { fed($n, $st, $ctx, $_[0]) }) }
      next;
    }
    if ($name eq 'trap') {
      # What a trap is given runs later, in this shell as it then stands: its functions are
      # known to it, and where it goes moves nothing that follows.
      my ($body) = grep { $_->{dyn} ne '' || $_->{q} || $_->{text} !~ /^-/ } @w[1 .. $#w];
      script($body, $st, $ctx, 'copy') if $body && ($body->{dyn} ne '' || $body->{text} ne '-');
      next;
    }
    if ($name eq 'shift' || ($name eq 'set' && grep { $_->{dyn} ne '' || $_->{text} eq '--' || $_->{text} !~ /^[-+]/ } @w[1 .. $#w])) {
      # `shift` takes words away from the front, and `set` with words of its own puts those
      # in their place. Where that runs for certain, "$1" and "$@" go on standing for what is
      # left; where it may not have run, "$1" is no longer known, and after a `set` nothing is.
      my $sure = $n->{after} eq '' && !@open && !$UNSURE && $alone;
      if ($name eq 'shift') {
        my $by = @w == 1 ? 1 : @w == 2 && $w[1]{dyn} eq '' && $w[1]{text} =~ /^\d{1,4}$/ ? $w[1]{text} : undef;
        if ($sure && defined $by) { splice(@CALLED, 0, $by > @CALLED ? scalar @CALLED : $by); @CALL = @CALLED }
        else { @CALL = () }
      }
      else {
        my ($at) = grep { $w[$_]{dyn} eq '' && $w[$_]{text} eq '--' } 1 .. $#w;
        my @new = defined $at ? @w[$at + 1 .. $#w] : grep { $_->{dyn} ne '' || $_->{text} !~ /^[-+]/ } @w[1 .. $#w];
        @CALLED = $sure ? @new : ();
        @CALL = @CALLED;
      }
      next;
    }
    my $handed = 0;     # set when the command is a function that runs the words it is given: 2 when as a script
    my %did;            # the words of this command that the function's body has already run
    if ($w[0]{dyn} eq '' && $st->{fn}{$w[0]{text}} && !$calling{$w[0]{text}}) {
      my $fn = $st->{fn}{$w[0]{text}};
      local $calling{$w[0]{text}} = 1;
      my $mark = @HANDED;
      {
        local @CALLED = @w[1 .. $#w];
        local @CALL = @CALLED;
        local $UNSURE = 0;
        # What is fed to the call is what a command in the function reads.
        local @OUTER = (@OUTER, @line[0 .. $nb - 1], @{$n->{redirs}} ? { words => [], assigns => [], redirs => $n->{redirs}, pipe => $n->{pipe} } : ());
        if ($fn->{brace}) {
          $here->(sub {
            my $in = $_[0] eq 'same' ? $st : state_copy($st);
            run($fn->{brace}, $in, $ctx, $fn->{loop});
            # Last in its pipeline, it runs in the shell itself under zsh: where it went may count.
            dirs_add($st->{dir}, $in->{dir}{alts}) if $_[0] ne 'same' && !$dead && $last_of->($idx);
          });
        }
        else { run($fn->{group}, state_copy($st), $ctx, $fn->{loop}) }
      }
      # A function named like the program it wraps, or one that runs the words it is given
      # ("$@"): those words are read as a command here too, where the walk through its body
      # has not come by them.
      %did = map { $_ => 1 } @HANDED[$mark .. $#HANDED];
      $handed = runs_args($fn);
      next unless prog($w[0]) =~ /^(?:git|gh)$/ || $handed;
    }

    my $far = '';       # set once the words hand what follows to another machine or session
    my $each = '';      # set once the words say what follows runs in more than one folder
    my $scripts = $handed == 2 ? 1 : 0;    # set once a quoted word after this point is a script
    my @moved;          # folders an `env -C` moves the rest of the words into
    my $bodies = 1;     # a heredoc of this command has yet to be read as a script
    my $first = 1;      # nothing but commands that run what follows them has been read
    for (my $i = 0; $i < @w; $i++) {
      my $x = $w[$i];
      if (defined $x->{name} && $x->{name} =~ $ENV_NAMES) { $env{$x->{name}} = $x; next }
      my $where = $ctx || $far || $each;
      # A file this command wrote, run by its path: as the command itself, or behind one that
      # runs what follows it (timeout 60 ./x.sh).
      if ($first && ($x->{dyn} ne '' || $x->{text} =~ m{/}) && (my $held = wrote_get($x, $st))) { script($held, $st, $where, '', \%env); last }
      if ($x->{dyn} ne '') { script($x, $st, $where, '', \%env) if $scripts && $x->{q}; $first = 0; next }
      my $t = $x->{text};
      my $b = prog($x);

      # Where the command to run starts, a word that only prints or looks up what follows it.
      last if $i && $ONLY_TEXT{$b} && ($first || ($handed && $i == 1));
      $first = 0 unless $BEFORE{$b} || defined $x->{name} || $t =~ /^-/ || $t =~ /^\d+(?:\.\d+)?[smhd]?$/;

      if ($t eq '-execdir') { $each = 'it runs once in each of several folders (find -execdir)'; next }
      if ($name eq 'env' && $t =~ /^(?:-C|--chdir)$/ && $i < $#w) { push @moved, $w[++$i]; next }
      if ($name eq 'env' && $t =~ /^--chdir=(.*)$/s) { push @moved, { text => $1, dyn => '', raw => raw($x) }; next }
      if ($FAR{$b}) { $far = "it runs through $b, in a folder that cannot be read from here"; $scripts = 1; next }
      # A shell of Windows: what it is handed is read as far as it reads like this shell's own.
      if ($OTHER_SHELL{$b}) { $far = "it runs through $b, a shell that cannot be read from here"; $scripts = 1; next }
      if ($TAKES_SCRIPT{$b}) { $scripts = 1; next }

      if ($SHELL{$b}) {
        # The shell's own words: -c and the script after it; else the file it is to run. An
        # option that takes a word of its own (-o pipefail) is not that file.
        my ($c, $file, $stdin, $check);
        for (my $k = $i + 1; $k < @w; $k++) {
          my $o = $w[$k];
          if ($o->{dyn} eq '' && !$o->{q} && $o->{text} =~ /^[-+]./) {
            # bash takes its long options with one dash as well: none of them is -c.
            if ($o->{text} =~ /^--?(?:rcfile|init-file)$/) { $k++; next }
            next if $o->{text} =~ /^--?(?:norc|noprofile|noediting|login|posix|restricted|verbose|debugger|pretty-print|dump-strings|dump-po-strings)$/;
            if ($o->{text} =~ /^-[A-Za-z]*c[A-Za-z]*$/) { $c = $k; last }
            $check = $o->{text} eq '-n' ? 1 : 0 if $o->{text} =~ /^[-+]n$/;
            $stdin = 1 if $o->{text} =~ /^-[A-Za-z]*s/;
            $k++ if $o->{text} =~ /^[-+][A-Za-z]*[oO]$/;
            next;
          }
          $file = $o;
          last;
        }
        # Told to with -n, it reads its script for mistakes and runs none of it.
        if ($check) { $bodies = 0; last }
        # What is fed to the shell is what a command in its script reads.
        local @OUTER = (@OUTER, @line[0 .. $nb - 1], @{$n->{redirs}} ? { words => [], assigns => [], redirs => $n->{redirs}, pipe => $n->{pipe} } : ());
        if (defined $c) {
          # The first word that is not an option, after the -c, is the script.
          my ($body) = grep { $_->{dyn} ne '' || $_->{q} || $_->{text} !~ /^[-+]./ } @w[$c + 1 .. $#w];
          script($body, $st, $where, '', \%env) if $body;
          # A script that is all one substitution is what the commands in it print.
          if ($body && $body->{subs} && $body->{text} eq '' && @{$body->{gaps}} == 1) {
            my @lines = grep { $_ } map { printed($_, $st) } @{$body->{subs}[0]};
            script(joined("\n", @lines), $st, $where, '', \%env) if @lines;
          }
        }
        elsif ($file && $file->{proc} && $file->{subs}) {
          # A file that is a substitution, <( ... ), holds what the commands in it print.
          my @lines = grep { $_ } map { printed($_, $st) } @{$file->{subs}[0]};
          script(joined("\n", @lines), $st, $where, '', \%env) if @lines;
        }
        elsif ($file && wrote_get($file, $st)) {
          script(wrote_get($file, $st), $st, $where, '', \%env);
        }
        elsif (!$file || $stdin || ($file->{dyn} eq '' && $file->{text} =~ m{^(?:-|/dev/stdin|/dev/fd/0)$})) {
          # Given no file, or told to with -s, it runs what it reads on standard input: what
          # it is fed, and what the commands before it in its pipeline print.
          fed($n, $st, $where, '', \%env);
          for my $m (@line[0 .. $nb - 1]) {
            my $p = printed($m, $st);
            script($p, $st, $where, '', \%env) if $p;
          }
        }
        $bodies = 0;
        last;
      }

      last if ($b eq 'git' || $b eq 'gh') && $did{$x};
      if ($b eq 'git') {
        my ($k, $c, $why, $cfg) = git_at(\@w, $i);
        last unless defined $k;
        if ($w[$k]{text} eq 'submodule') {
          my ($f) = grep { $w[$_]{dyn} eq '' && $w[$_]{text} eq 'foreach' } $k + 1 .. $#w;
          last unless defined $f;
          $each = 'it runs once in each of several folders (git submodule foreach)';
          $scripts = 1;
          $i = $f;
          next;
        }
        push @HANDED, "$x";
        $HOOK{git}->({ n => $n, w => \@w, i => $i, k => $k, c => $c, cfg => $cfg, why => $why, st => $st, dir => dirs_copy($st->{dir}),
          env => \%env, where => $where, moved => \@moved, line => \@line, nb => $nb, outer => [@OUTER], stdin => $name eq 'xargs' });
        last;
      }
      if ($b eq 'gh') {
        push @HANDED, "$x";
        $HOOK{gh}->({ n => $n, w => \@w, i => $i, st => $st, dir => dirs_copy($st->{dir}), env => \%env, where => $where, moved => \@moved,
          line => \@line, nb => $nb, outer => [@OUTER], stdin => $name eq 'xargs' });
        last;
      }

      script($x, $st, $where, '', \%env) if $scripts && $x->{q};
    }
    fed($n, $st, $ctx || $far || $each, '', \%env) if $bodies && $scripts;
  }
  dirs_add($st->{dir}, $pend) if $pend;
}

# --- the hook's input

# Reads the hook's input: JSON, as bytes. Strings come back as bytes too, with their escapes
# resolved. Dies on anything that is not JSON.
sub json_in {
  my ($s) = @_;
  pos($s) = 0;
  my $v = json_value(\$s);
  $s =~ /\G\s*\z/gc or die "text after the JSON value\n";
  return $v;
}

sub json_value {
  my ($r) = @_;
  $$r =~ /\G\s*/gc;
  return json_string($r) if $$r =~ /\G"/gc;
  if ($$r =~ /\G\{/gc) {
    my %h;
    return \%h if $$r =~ /\G\s*\}/gc;
    while (1) {
      $$r =~ /\G\s*"/gc or die "an object key is missing\n";
      my $k = json_string($r);
      $$r =~ /\G\s*:/gc or die "an object key has no value\n";
      $h{$k} = json_value($r);
      next if $$r =~ /\G\s*,/gc;
      $$r =~ /\G\s*\}/gc or die "an object is not closed\n";
      return \%h;
    }
  }
  if ($$r =~ /\G\[/gc) {
    my @a;
    return \@a if $$r =~ /\G\s*\]/gc;
    while (1) {
      push @a, json_value($r);
      next if $$r =~ /\G\s*,/gc;
      $$r =~ /\G\s*\]/gc or die "an array is not closed\n";
      return \@a;
    }
  }
  return $1 if $$r =~ /\G(-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)/gc;
  return $1 eq 'null' ? undef : $1 if $$r =~ /\G(true|false|null)/gc;
  die "not a JSON value\n";
}

# A string, from just after its opening quote. Read run by run, so its length sets no limit.
sub json_string {
  my ($r) = @_;
  my $out = '';
  my %plain = (n => "\n", t => "\t", r => "\r", b => "\b", f => "\f");
  while (1) {
    $out .= $1 if $$r =~ /\G([^"\\]+)/gc;
    return $out if $$r =~ /\G"/gc;
    if ($$r =~ /\G\\u([dD][89abAB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})/gc) {
      $out .= utf8_of(0x10000 + ((hex($1) - 0xD800) << 10) + (hex($2) - 0xDC00));
    }
    elsif ($$r =~ /\G\\u([0-9a-fA-F]{4})/gc) { $out .= utf8_of(hex $1) }
    elsif ($$r =~ /\G\\(["\\\/bfnrt])/gc) { $out .= exists $plain{$1} ? $plain{$1} : $1 }
    else { die "a string is not closed\n" }
  }
}

sub utf8_of { my $c = chr $_[0]; utf8::encode($c); return $c }

# A decision, as the JSON a PreToolUse hook answers with.
sub answer {
  my ($decision, $reason) = @_;
  $reason =~ s/([\\"])/\\$1/g;
  $reason =~ s/\n/\\n/g;
  $reason =~ s/\t/\\t/g;
  $reason =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord $1)/ge;
  return qq({"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"$decision","permissionDecisionReason":"$reason"}}\n);
}
# --- end of the shell reader ----------------------------------------------------------------

my $MAX = 20;            # pushes followed one by one; past that the command is a sweep
my $LONGEST = 250_000;   # characters of command that are followed; past that the push guard asks
my $PATIENCE = 8;        # seconds a command is followed for; past that the push guard asks
my $GUARDED = qr/push|ready|update-branch|PullRequest|Branch|updateRef|merges|refs|contents|graphql/;   # no command acted on is written without one of these
my (%own, @sites, $many, $ERR, %added, %gone, $configured, $switched);

# How the program ends, for the launcher that started it: 10, nothing to say; 11, its answer is
# written; 2, it could not do its work, and says why. Any other end is a program that did not
# run to its end, and the launcher blocks the call.
sub fail { print $ERR "pr-push-guard: $_[0]\n"; exit 2 }

# Quotes and backslashes inside a word do not change what it says (pu""sh is push), so the
# words above are looked for with those taken out.
$WANT = sub { my $flat = $_[0]; $flat =~ s/\\\n//g; $flat =~ tr/'"\\//d; return $flat =~ $GUARDED };
$ENV_NAMES = qr/^(?:GH_REPO|GIT_DIR|GIT_CONFIG_COUNT)$/;
$HOOK{git} = \&on_git;
$HOOK{gh} = \&on_gh;

sub site {
  my (%s) = @_;
  if (@sites >= $MAX) { $many = 1; die "many\n" }
  push @sites, \%s;
}

my $PUSH_TAKES = qr/^(?:-o|--push-option|--receive-pack|--exec|-P|--prefix)$/;   # options of push and subtree push that take a word

# The remote a push names and the branches it sends, read from the words after `push`.
sub push_args {
  my ($w, $k) = @_;
  my ($remote, $fallback, @branches);
  for (my $i = $k + 1; $i < @$w; $i++) {
    my $x = $w->[$i];
    if ($x->{dyn} eq '' && $x->{text} =~ /^-/) {
      # --repo says where to push only when no remote is named in its own place.
      if ($x->{text} =~ /^--repo=(.*)$/s) { $fallback = { text => $1, dyn => '', raw => raw($x) } }
      elsif ($x->{text} eq '--repo') { $i++; $fallback = $w->[$i] if $i < @$w }
      elsif ($x->{text} =~ $PUSH_TAKES) { $i++ }
      next;
    }
    if (!defined $remote) { $remote = $x; next }
    next if $x->{dyn} ne '';
    (my $b = $x->{text}) =~ s/^\+//;
    $b =~ s/^.*://s;
    $b =~ s{^refs/heads/}{};
    push @branches, $b if $b ne '' && $b ne 'HEAD' && $b =~ m{^[A-Za-z0-9._/-]+$};
  }
  return (defined $remote ? $remote : $fallback, \@branches);
}

# Whether a push only shows what it would send, or its own help: it sends nothing. The last of
# --dry-run and --no-dry-run stands, and a word that an option takes is not an option.
sub sends_nothing {
  my ($w, $k) = @_;
  my $dry = 0;
  for (my $i = $k + 1; $i < @$w; $i++) {
    my $x = $w->[$i];
    next unless $x->{dyn} eq '' && !$x->{q} && $x->{text} =~ /^-/;
    my $t = $x->{text};
    if ($t =~ $PUSH_TAKES || $t eq '--repo') { $i++; next }
    if ($t eq '--no-dry-run') { $dry = 0 }
    elsif ($t =~ /^(?:--dry-run|--help|-h|-[A-Za-z]*n[A-Za-z]*)$/) { $dry = 1 }
  }
  return $dry;
}

# The settings that decide which repo a push goes to: a remote's address, the remote pushes go
# to by default, a branch's remote, and a rewrite of addresses.
my $REDIRECTS = qr/^(?:remote\.pushdefault|remote\..+\.(?:push)?url|branch\..+\.(?:push)?remote|url\..+\.(?:push)?insteadof)$/i;

# Whether a `git config` may change where a push goes: it gives one of those settings a value,
# or a setting whose name cannot be read off. Asking for a value changes nothing.
sub redirects {
  my (@rest) = @_;
  my (@plain, $takes_away);
  for (my $j = 0; $j < @rest; $j++) {
    my $x = $rest[$j];
    if ($x->{dyn} eq '' && !$x->{q} && $x->{text} =~ /^-/) {
      return 0 if $x->{text} =~ /^(?:--get|--get-all|--get-regexp|--get-urlmatch|-l|--list)$/;
      $takes_away = 1 if $x->{text} =~ /^(?:--unset|--unset-all|--remove-section|--rename-section)$/;
      $j++ if $x->{text} =~ /^(?:-f|--file|--blob|--type|--default|--comment)$/;
      next;
    }
    push @plain, $x;
  }
  return 0 if @plain && $plain[0]{dyn} eq '' && $plain[0]{text} =~ /^(?:get|list)$/;
  my $takes = $takes_away ? 1 : 2;      # words a change is written with: the name, and a value unless it takes one away
  if (@plain && $plain[0]{dyn} eq '' && $plain[0]{text} =~ /^(?:set|unset|rename-section|remove-section)$/) {
    $takes = 1 if shift(@plain)->{text} ne 'set';
  }
  # A name alone only asks what the setting holds.
  return 0 if @plain < $takes;
  return $plain[0]{dyn} ne '' || $plain[0]{text} =~ $REDIRECTS ? 1 : 0;
}

# A `git` command: a site when it is a push, or a subtree push.
sub on_git {
  my ($a) = @_;
  my ($w, $k) = ($a->{w}, $a->{k});
  my $sub = $w->[$k]{text};
  if ($sub =~ /^(?:clone|init|worktree|remote)$/) { makes($a, $sub, @$w[$k + 1 .. $#$w]); return }
  # After these, where a push goes may no longer be what the repo says when the guard runs.
  if ($sub eq 'config') { $configured = $switched = 1 if redirects(@$w[$k + 1 .. $#$w]); return }
  $switched = 1 if $sub =~ /^(?:checkout|switch|branch)$/;
  my $subtree = 0;
  if ($sub eq 'subtree') {
    # `git subtree push` sends a folder's history to a repo of its own.
    my ($p) = grep { $w->[$_]{dyn} ne '' || $w->[$_]{text} !~ /^-/ } grep { $_ == $k + 1 || $w->[$_ - 1]{text} !~ /^(?:-P|--prefix)$/ } $k + 1 .. $#$w;
    return unless defined $p && $w->[$p]{dyn} eq '' && $w->[$p]{text} eq 'push';
    ($k, $sub, $subtree) = ($p, 'push', 1);
  }
  return unless $sub eq 'push';
  return if sends_nothing($w, $k);
  my $dir = $a->{dir};
  go($dir, 'env -C', $_, 1) for @{$a->{moved}};
  go($dir, 'git -C', $_, 1) for @{$a->{c}};
  my $why = $a->{why};
  $why = 'it names the repo with GIT_DIR' if !defined $why && $a->{env}{GIT_DIR};
  $why = 'it gives git settings through GIT_CONFIG_COUNT' if !defined $why && $a->{env}{GIT_CONFIG_COUNT};
  # A setting given through `git -c` counts for this push as one set before it.
  my $bent = grep { $_->{dyn} ne '' || (split /=/, $_->{text}, 2)[0] =~ $REDIRECTS } @{$a->{cfg}};
  my ($remote, $branches) = push_args($w, $k);
  site(kind => 'push', dir => $dir, why => $a->{where} || $why || '', remote => $remote,
    branches => $branches, subtree => $subtree, loop => $a->{n}{loop}, configured => $configured || $bent, switched => $switched || $bent);
}

# A repo the command itself makes is not there to be read when the guard runs, so what the
# command says of it is kept: %NEWDIR holds, by folder, { remotes } for a clone or an init,
# { of } for a worktree of the repo in that folder; %added the remotes it gives a repo that
# is there. Only what can be read off is kept.
my %TAKES = (
  clone    => qr/^(?:-b|--branch|-o|--origin|-c|--config|--depth|--reference|--reference-if-able|--separate-git-dir|-j|--jobs|--filter|-u|--upload-pack|--template|--shallow-since|--shallow-exclude|--server-option|--bundle-uri)$/,
  init     => qr/^(?:-b|--initial-branch|--template|--separate-git-dir|--object-format|--ref-format)$/,
  worktree => qr/^(?:-b|-B|--reason)$/,
  remote   => qr/^(?:-t|-m)$/,
);

sub makes {
  my ($a, $sub, @rest) = @_;
  my $dir = $a->{dir};
  go($dir, 'env -C', $_, 1) for @{$a->{moved}};
  go($dir, 'git -C', $_, 1) for @{$a->{c}};
  my (@given, %opt);
  for (my $i = 0; $i < @rest; $i++) {
    my $x = $rest[$i];
    if ($x->{dyn} ne '' || $x->{text} !~ /^-/) { push @given, $x; next }
    $opt{$x->{text}} = $x->{text} =~ $TAKES{$sub} && $i < $#rest ? $rest[++$i]{text} : 1;
  }
  my $said = sub { my ($x) = @_; return defined $x && $x->{dyn} eq '' ? $x->{text} : '' };
  for my $f (grep { !defined $_->{why} } @{$dir->{alts}}) {
    # An address without a colon is a folder on this machine, named from where the command runs.
    my $full = sub { my ($x) = @_; return $x->{dyn} eq '' && $x->{text} =~ /:/ ? $x->{text} : spot($f, $x) };
    if ($sub eq 'clone') {
      next if !@given || $opt{'--bare'} || $opt{'--mirror'};
      my ($from, $to) = @given;
      my $url = $full->($from);
      next unless defined $url;
      if (!defined $to) { (my $name = $url) =~ s{/+\z}{}; $name =~ s{\.git\z}{}; $name =~ s{.*[/:]}{}s; $to = { text => $name, dyn => '' } }
      my $path = spot($f, $to);
      my ($name) = grep { defined } $opt{'-o'}, $opt{'--origin'}, 'origin';
      $NEWDIR{$path} = { remotes => { $name => $url } } if defined $path;
    }
    elsif ($sub eq 'init') {
      next if $opt{'--bare'};
      my $path = @given ? spot($f, $given[0]) : $f->{at};
      $NEWDIR{$path} = { remotes => {} } unless !defined $path || ($NEWDIR{$path} && $NEWDIR{$path}{remotes});
    }
    elsif ($sub eq 'worktree') {
      my $path = @given > 1 && $said->($given[0]) eq 'add' ? spot($f, $given[1]) : undef;
      $NEWDIR{$path} = { of => $f->{at} } if defined $path;
    }
    else {
      # `git remote`: what it lists or shows changes nothing.
      my $verb = @given ? ($given[0]{dyn} eq '' ? $given[0]{text} : '?') : '';
      next if $verb =~ /^(?:|show|get-url|prune|update|set-head|set-branches)$/;
      $switched = 1;
      my $name = @given > 1 && $given[1]{dyn} eq '' ? $given[1]{text} : undef;
      # What it changes is kept by the repo's main checkout, so that a push from any folder
      # of the repo finds it.
      my ($here) = resolve($f);
      my $rec = defined $here ? record_of($here) : undef;
      my $repo = $rec ? $rec->{main} : $f->{at};
      if ($verb =~ /^(?:remove|rm|rename)$/ && defined $name) { $gone{$repo}{$name} = 1; next }
      if ($verb !~ /^(?:add|set-url)$/ || !defined $name) { $configured = 1; next }
      # The address the name stands for from here on. One that cannot be read off, or an
      # option that changes what it is for (a second address, one for pushing only), leaves
      # the name standing for a repo that is not followed: ''.
      my $url = @given == 3 && !(grep { $_ ne '-f' && $_ ne '--fetch' } keys %opt) ? $full->($given[2]) : undef;
      $url = '' unless defined $url;
      my ($made) = made_at($f->{at});
      if ($made && $made->{remotes}) { $made->{remotes}{$name} = $url; next }
      # `remote add` of a name the repo has fails, and the address stays what it was, unless
      # the command took the name away first.
      next if $verb eq 'add' && !$gone{$repo}{$name} && defined $here && defined git_out('-C', $here, 'remote', 'get-url', $name);
      $added{$repo}{$name} = $url;
    }
  }
}

# The folder the command makes that a path lies in, and that folder's name.
sub made_at {
  my ($at) = @_;
  for (my $k = $at; $k ne ''; $k =~ s{/[^/]*\z}{}) {
    return ($NEWDIR{$k}, $k) if $NEWDIR{$k};
  }
  return;
}

# What the commands of a list show of a GraphQL query: what they print, the words they are
# given, and what the files among those words hold.
sub shown_by {
  my ($list, $st, $held, $depth) = @_;
  my @t;
  return @t if $depth > 8;
  for my $m (@$list) {
    if (my $in = $m->{group} || $m->{brace}) { push @t, shown_by($in, $st, $held, $depth + 1); next }
    my $p = printed($m, $st);
    push @t, $p->{text} if $p;
    my @v = @{$m->{words} || []};
    push @t, map { $_->{text} } @v;
    push @t, map { $held->($_) } grep { $_->{dyn} ne '' || ($_->{text} !~ /^-/ && length $_->{text} < 1024) } @v[1 .. ($#v > 12 ? 12 : $#v)] if @v > 1;
    for my $r (@{$m->{redirs} || []}) {
      push @t, $r->{here}{text} if $r->{here};
      push @t, $held->($r->{word}) if $r->{op} eq '<';
    }
  }
  return @t;
}

# A `gh` command: a site when it marks a PR ready, updates a PR's branch, or moves a branch
# through the API.
sub on_gh {
  my ($a) = @_;
  my ($w, $i, %env) = ($a->{w}, $a->{i}, %{$a->{env}});
  my (@plain, $named, $kind, $why);
  for (my $k = $i + 1; $k < @$w; $k++) {
    my $y = $w->[$k];
    last if !$y->{q} && $y->{dyn} eq '' && $y->{text} eq '--';      # what follows is handed on to git
    if (!$y->{q} && $y->{text} =~ /^(?:-R|--repo)$/ && $y->{dyn} eq '') { $k++; $named = $w->[$k] if $k < @$w; next }
    if (!$y->{q} && $y->{text} =~ /^(?:-R|--repo=)(.*)$/s) { $named = { text => $1, dyn => $y->{dyn}, raw => raw($y) }; next }
    push @plain, $y unless $y->{dyn} eq '' && !$y->{q} && $y->{text} =~ /^-/;
  }
  my ($noun, $verb) = map { defined $_ && $_->{dyn} eq '' ? $_->{text} : '' } @plain[0, 1];
  if ($noun eq 'repo' && $verb eq 'clone' && @plain > 2 && !grep { $_->{dyn} ne '' } @plain[2 .. ($#plain < 3 ? $#plain : 3)]) {
    # `gh repo clone owner/repo [folder]` makes a clone whose origin is that repo.
    my $from = $plain[2]{text};
    $from = "https://github.com/$from" unless $from =~ /:/;
    my $to = @plain > 3 ? $plain[3]{text} : $from;
    if (@plain <= 3) { $to =~ s{/+\z}{}; $to =~ s{\.git\z}{}; $to =~ s{.*[/:]}{}s }
    $NEWDIR{path_from($_, $to)} = { remotes => { origin => $from } } for grep { !defined $_->{why} } @{$a->{dir}{alts}};
    return;
  }
  if ($noun eq 'repo' && $verb eq 'create' && @plain > 2 && $plain[2]{dyn} eq '' && grep { $_->{dyn} eq '' && $_->{text} =~ /^(?:--clone|-c)$/ } @$w[$i + 1 .. $#$w]) {
    # `gh repo create [owner/]name --clone` makes a clone of the new repo in a folder of its
    # name. With no owner given, the repo is the signed-in user's, who cannot be read here.
    my $from = $plain[2]{text};
    (my $to = $from) =~ s{.*/}{}s;
    my $url = $from =~ m{^[^/]+/[^/]+$} ? "https://github.com/$from" : '';
    $NEWDIR{path_from($_, $to)} = { remotes => { origin => $url } } for grep { !defined $_->{why} } @{$a->{dir}{alts}};
    return;
  }
  if ($noun eq 'pr' && $verb eq 'ready') {
    # `--undo` turns a PR back into a draft, which buys no review.
    $kind = 'ready' unless grep { $_->{dyn} eq '' && $_->{text} eq '--undo' } @$w[$i + 1 .. $#$w];
  }
  elsif ($noun eq 'pr' && $verb eq 'update-branch') { $kind = 'update' }
  elsif ($noun eq 'api') {
    # The API calls that move a branch: a pull's update-branch, and, when the call can write,
    # a merge, a git ref, or a file's contents. In GraphQL, the mutations that do the same.
    my @rest = @$w[$i + 1 .. $#$w];
    my ($path) = grep { $_->{text} =~ m{/update-branch\b} } @rest;
    ($path) = grep { $_->{text} =~ m{(?:^|/)repos/[^/]*/[^/]*/(?:merges\b|git/refs\b|contents/)} } @rest
      if !defined $path && api_writes(\@rest);
    if (defined $path) {
      $kind = 'update';
      if (raw($path) =~ m{repos/(?:\{owner\}|:owner)/(?:\{repo\}|:repo)/}) { }
      elsif ($path->{text} =~ m{(?:^|/)repos/([^/]+)/([^/]+)/} && $path->{dyn} eq '') {
        $named = { text => "$1/$2", dyn => '', raw => raw($path) } unless defined $named;
      }
      elsif (!defined $named) { $why = 'it names the repo in a way that cannot be read (' . brief(raw($path)) . ')' }
    }
    else {
      # Only a GraphQL call holds a query: a call to an address that can be read off, and is
      # another, is not looked through. The address is the first word after `api` that is
      # neither an option nor what an option takes.
      my ($at) = grep { $rest[$_]{dyn} eq '' && $rest[$_]{text} eq 'api' } 0 .. $#rest;
      my $to;
      for (my $j = (defined $at ? $at : -1) + 1; $j < @rest; $j++) {
        my $y = $rest[$j];
        if ($y->{dyn} eq '' && !$y->{q} && $y->{text} =~ /^-/) {
          $j++ if $y->{text} =~ /^(?:-H|--header|-f|--raw-field|-F|--field|-X|--method|--input|-q|--jq|-t|--template|--hostname|--cache|-p|--preview)$/;
          next;
        }
        $to = $y;
        last;
      }
      return if $to && $to->{dyn} eq '' && $to->{text} !~ /graphql/i;
      # The query is read wherever the command shows it: in a word, in what a substitution or
      # the commands that filled a variable print or are given, in a file (as the command
      # wrote it, or as it lies on disk), or fed in.
      my $st = $a->{st};
      my @said = map { $_->{text} } @rest;
      my $held = sub {      # what the file a word names holds
        my ($word) = @_;
        my $got = wrote_get($word, $st);
        return ($got->{text}) if $got;
        return () if $word->{dyn} ne '';
        my @texts;
        for my $f (grep { !defined $_->{why} } @{$a->{dir}{alts}}) {
          my $path = path_from($f, $word->{text});
          next unless -f $path && -s _ < 1_000_000 && open(my $fh, '<', $path);
          push @texts, do { local $/; scalar <$fh> };
          close $fh;
        }
        return @texts;
      };
      for my $j (0 .. $#rest) {
        my $x = $rest[$j];
        push @said, shown_by($_, $st, $held, 0) for @{$x->{subs} || []}, @{$x->{via} || []};
        my $code = (code_of($x))[0];
        if ($code =~ /^(?:-[A-Za-z]*F|--field=)?query=\@(.+)$/s && $1 ne '-') {
          push @said, $x->{dyn} eq '' ? $held->({ text => $1, dyn => '' }) : map { $_->{text} } grep { $_ } $st->{wrote}{"?$1"};
        }
        elsif ($x->{dyn} eq '' && $x->{text} eq '--input' && $j < $#rest) { push @said, $held->($rest[$j + 1]) unless $rest[$j + 1]{dyn} eq '' && $rest[$j + 1]{text} eq '-' }
        elsif ($x->{dyn} eq '' && $x->{text} =~ /^--input=(.+)$/s && $1 ne '-') { push @said, $held->({ text => $1, dyn => '' }) }
      }
      for my $r (@{$a->{n}{redirs}}) {
        push @said, $r->{here}{text} if $r->{here};
        push @said, $r->{word}{text} if $r->{op} eq '<<<';
        push @said, $held->($r->{word}) if $r->{op} eq '<';
      }
      push @said, shown_by([@{$a->{line}}[0 .. $a->{nb} - 1]], $st, $held, 0) if $a->{nb};
      if (grep { /markPullRequestReadyForReview/ } @said) { $kind = 'ready'; $why = 'it names the pull request by its id, not by a repo' }
      elsif (grep { /updatePullRequestBranch/ } @said) { $kind = 'update'; $why = 'it names the pull request by its id, not by a repo' }
      elsif (grep { /createCommitOnBranch|mergeBranch|updateRef\b/ } @said) { $kind = 'update'; $why = 'it names the branch inside a GraphQL call' }
    }
  }
  return unless defined $kind;
  if ($kind ne 'update' || $noun eq 'pr') {
    my ($url) = grep { $_->{dyn} eq '' && $_->{text} =~ m{github\.com/[^/]+/[^/]+/pull/} } @plain;
    if (defined $url && !defined $named) {
      $url->{text} =~ m{github\.com/([^/]+)/([^/]+)/pull/};
      $named = { text => "$1/$2", dyn => '', raw => raw($url) };
    }
  }
  if (!defined $named && $env{GH_REPO}) {
    $named = { text => $env{GH_REPO}{value}, dyn => $env{GH_REPO}{dyn}, raw => raw($env{GH_REPO}) };
  }
  my $dir = $a->{dir};
  go($dir, 'env -C', $_, 1) for @{$a->{moved}};
  site(kind => $kind, dir => $dir, why => $a->{where} || $why || '', named => $named, loop => $a->{n}{loop});
}

# --- which repo a folder is, and what it answers -------------------------------------------

# The owner, and owner/repo, of an address on github.com, in lower case.
sub owner_slug {
  my ($url) = @_;
  return ('', '') unless defined $url && $url =~ m{^(?:[a-z+]+://)?(?:[^@/]+@)?github\.com[:/]([^/]+)/(.*)$}is;
  my ($owner, $rest) = (lc $1, lc $2);
  $rest =~ s{/+\z}{};
  $rest =~ s/\.git\z//;
  return ($owner, $rest =~ m{/} ? '' : "$owner/$rest");
}

# Reads a folder's repo and its answer. The record is kept in the main checkout: for a
# worktree that is the folder holding the common git dir. Where the git dir is not a `.git`
# under its checkout (a submodule, a git dir kept apart), the repo's own top folder is used.
# Nothing comes back when the folder is not in a git repo.
my %record;
sub record_of {
  my ($dir) = @_;
  return $record{$dir} if exists $record{$dir};
  my $common = shell_path(git_out('-C', $dir, 'rev-parse', '--path-format=absolute', '--git-common-dir'));
  return $record{$dir} = undef unless defined $common && $common =~ m{^/};
  my $main;
  if ($common =~ m{^(.*)/\.git/*\z}s) { $main = $1 eq '' ? '/' : $1 }
  else {
    $main = shell_path(git_out('-C', $dir, 'rev-parse', '--show-toplevel'));
    $main = $common unless defined $main && $main =~ m{^/};
  }
  (my $repo = $main) =~ s{.*/}{}s;
  my $md = "$main/CLAUDE.local.md";
  my $status = '';
  if (open my $fh, '<', $md) {
    while (my $line = <$fh>) { $status = lc $1 while $line =~ /auto-review on push:\s*[*_]*(yes|no)(?![A-Za-z])/ig }
    close $fh;
  }
  my $origin = git_out('-C', $main, 'remote', 'get-url', '--push', 'origin');
  my ($owner, $slug) = owner_slug($origin);
  my $presumed = 0;
  if ($status eq '' && $owner ne '' && $own{$owner}) { $status = 'no'; $presumed = 1 }
  return $record{$dir} = { dir => $dir, common => $common, main => $main, repo => $repo, md => $md,
    status => $status, presumed => $presumed, slug => $slug, origin => $origin };
}

# The same for a folder that is not there yet because the command itself makes it. A clone or
# an init is a repo of its own, with nothing recorded, judged by the origin the command gives
# it. A worktree belongs to the repo it is added from. A plain folder (mkdir) lies in whatever
# repo holds the folder above it.
sub made_record {
  my ($at) = @_;
  my ($made, $k) = made_at($at);
  return unless $made;
  if (defined $made->{of}) { return -d $made->{of} ? record_of($made->{of}) : made_record($made->{of}) }
  if (!$made->{remotes}) {
    (my $up = $k) =~ s{/[^/]*\z}{};
    return if $up eq '';
    return -d $up ? record_of($up) : made_record($up);
  }
  my ($owner, $slug) = owner_slug($made->{remotes}{origin});
  my $presumed = $owner ne '' && $own{$owner} ? 1 : 0;
  (my $repo = $k) =~ s{.*/}{}s;
  return { dir => $at, common => "$k/.git", main => $k, repo => $repo, md => "$k/CLAUDE.local.md",
    status => $presumed ? 'no' : '', presumed => $presumed, slug => $slug, origin => $made->{remotes}{origin}, remotes => $made->{remotes} };
}

# The address the command itself gave a remote of the repo a folder is in: nothing when it
# gave none, '' when it changed the address in a way that is not followed.
sub given {
  my ($r, $name, $at) = @_;
  for my $k ($at, $r->{main}) { return $added{$k}{$name} if defined $k && $added{$k} && defined $added{$k}{$name} }
  return;
}

# Whether an address starts with a Windows drive: a folder on this machine, although it holds
# a colon as an address elsewhere does.
sub on_drive { return $WINDOWS && defined $_[0] && $_[0] =~ m{^[A-Za-z]:[/\\]} ? 1 : 0 }

# The address of a remote: what the command itself gave it, else what git says.
sub remote_url {
  my ($r, $name, $at) = @_;
  my $new = given($r, $name, $at);
  return $new if defined $new;
  return $r->{remotes}{$name} if $r->{remotes};
  return $r->{origin} if $name eq 'origin';
  return git_out('-C', $r->{main}, 'remote', 'get-url', '--push', $name);
}

# The remote a push with none named goes to, as the repo is set when the guard runs: the
# branch's own push remote, the repo's, the branch's remote, else origin.
sub default_remote {
  my ($r, $here) = @_;
  return 'origin' if $r->{remotes} || !defined $here;
  my $branch = git_out('-C', $here, 'symbolic-ref', '--short', '-q', 'HEAD');
  my $set = git_out('-C', $here, 'config', '--get-regexp', '^(remote\\.pushdefault|branch\\..*\\.(pushremote|remote))$');
  my %set = map { /^(\S+)\s+(.*)$/ ? ($1 => $2) : () } split /\n/, defined $set ? $set : '';
  my ($to) = grep { defined } (defined $branch ? $set{"branch.$branch.pushremote"} : undef), $set{'remote.pushdefault'},
    (defined $branch ? $set{"branch.$branch.remote"} : undef);
  return defined $to && $to ne '.' ? $to : 'origin';
}

# Whether a push goes to a repo on this machine, where no bot sees it: its remote is a folder
# (an address without a colon, or a file: URL). A name the repo has as a remote is that
# remote, whatever it looks like. With no remote named, the push goes where the branch is set
# to push, which is asked of git only when origin itself is a folder or missing. Nothing is
# taken as staying here once the command has changed the repo's settings.
sub stays_here {
  my ($s, $r, $at, $here) = @_;
  my $rm = $s->{remote};
  return 0 if $s->{configured} || (defined $rm && $rm->{dyn} ne '');
  my $name = defined $rm ? $rm->{text} : 'origin';
  my $addr = remote_url($r, $name, $at);
  $addr = $name if !defined $addr && defined $rm && ($name =~ m{[:/]} || $name =~ /^[.~]/ || (defined $here && $name !~ /^-/ && -d "$here/$name"));
  if (!defined $rm && (!defined $addr || ($addr ne '' && $addr !~ /:/) || $addr =~ /^file:/ || on_drive($addr))) {
    return 0 if $s->{switched};
    my $to = default_remote($r, $here);
    $addr = remote_url($r, $to, $at) if $to ne 'origin';
  }
  return defined $addr && $addr ne '' && ($addr !~ /:/ || $addr =~ /^file:/ || on_drive($addr)) ? 1 : 0;
}

# --- the timeline filter of post mode --------------------------------------------------------

# Prints the time of the first Copilot review request within two minutes after <since>, read
# from the pages of a PR's timeline on standard input.
sub requested {
  my ($since_text) = @_;
  require JSON::PP;
  require Time::Local;
  my $epoch = sub {
    return unless defined $_[0] && $_[0] =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z$/;
    return Time::Local::timegm($6, $5, $4, $3, $2 - 1, $1);
  };
  my $since = $epoch->($since_text);
  exit 0 unless defined $since;
  my $json = JSON::PP->new->utf8;
  my $text = do { local $/; <STDIN> };
  exit 0 unless defined $text;
  eval {
    $json->incr_parse($text);
    while (defined(my $page = $json->incr_parse)) {
      for my $e (ref $page eq 'ARRAY' ? @$page : ()) {
        next unless ref $e eq 'HASH' && defined $e->{event} && $e->{event} eq 'review_requested';
        my $who = ref $e->{requested_reviewer} eq 'HASH' ? $e->{requested_reviewer}{login} : undef;
        my $at = $epoch->($e->{created_at});
        next unless defined $who && $who =~ /copilot/i && defined $at;
        if ($at - $since >= 0 && $at - $since < 120) { print "$e->{created_at}\n"; exit 0 }
      }
    }
  };
  exit 0;
}

# --- the hook ---------------------------------------------------------------------------------

open($ERR, '>&', \*STDERR) or exit 2;
open(STDERR, '>', '/dev/null');

# A fault anywhere below blocks the call and says so: a guard that dies must not let a push by.
eval { hook(); 1 } or fail("could not read the command: $@");

sub hook {
  my $mode = @ARGV ? $ARGV[0] : 'pre';
  requested($ARGV[1]) if $mode eq 'requested';
  my $raw = do { local $/; <STDIN> };
  my $in = eval { json_in(defined $raw ? $raw : '') };
  fail('the hook input could not be read as JSON') unless ref $in eq 'HASH';
  my $cmd = ref $in->{tool_input} eq 'HASH' ? $in->{tool_input}{command} : undef;
  exit 10 unless defined $cmd && !ref $cmd && $WANT->($cmd);
  my $from = session_folder($in->{cwd});
  $KNOWN{CLAUDE_JOB_DIR} = job_dir($in);
  $own{lc $_} = 1 for split ' ', (defined $ENV{PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS} ? $ENV{PR_PUSH_GUARD_NO_AUTOREVIEW_OWNERS} : '');

  my ($unknown, $yes, $missing, $missing_md, $post);
  my ($pushes, $ready, $inloop) = (0, 0, 0);

  if (length $cmd > $LONGEST) {
    $unknown = 'it is too long to be followed (' . length($cmd) . ' characters)';
  } else {
    # A command that takes this long to follow is not followed to its end.
    local $SIG{ALRM} = sub { die "slow\n" };
    alarm $PATIENCE;
    my $read = eval { run(parse($cmd), state_new($from), ''); 1 };
    my $stopped = $@;
    alarm 0;
    if (!$read) {
      if ($stopped eq "deep\n") { $unknown = 'its commands are nested too deep, or are too many, to be followed' }
      elsif ($stopped eq "slow\n") { $unknown = "it takes more than $PATIENCE seconds to follow" }
      elsif ($stopped ne "many\n") { die $stopped }
    }
    exit 10 unless @sites || defined $unknown;
  }

  for my $s (@sites) {
    if ($s->{kind} eq 'ready') { $ready++ } else { $pushes++ }
    $inloop = 1 if $s->{loop};

    # A gh command that names its repo: the folder it runs in may be a checkout of that very
    # repo, and then its record is the answer.
    if (defined $s->{named}) {
      my $nm = $s->{named};
      if ($nm->{dyn} ne '') { $unknown = 'it names the repo through a shell variable (' . brief(raw($nm)) . ')' unless defined $unknown; next }
      my @part = grep { length } split m{[/:]+}, lc $nm->{text};
      $part[-1] =~ s/\.git\z// if @part;
      my ($owner, $slug) = @part >= 2 ? ($part[-2], "$part[-2]/$part[-1]") : ('', lc $nm->{text});
      my $matched = 0;
      for my $f ($s->{why} ne '' ? () : @{$s->{dir}{alts}}) {
        my ($here) = resolve($f);
        my $r = defined $here ? record_of($here) : undef;
        next unless $r && $r->{slug} ne '' && $r->{slug} eq $slug;
        $matched = 1;
        if ($r->{status} eq 'yes') { $yes = $r->{repo} unless defined $yes }
        elsif ($r->{status} ne 'no' && !defined $missing) { ($missing, $missing_md) = ($r->{repo}, $r->{md}) }
      }
      if (!$matched && !$own{$owner}) {
        $unknown = "it names the repo as $slug, which is not the repo of the folder it runs in, so no record can be read" unless defined $unknown;
      }
      next;
    }

    if ($s->{why} ne '') { $unknown = $s->{why} unless defined $unknown; next }
    # Every folder the command may be in when it gets here is judged; one that asks is enough.
    # A folder that is in no repository pushes nothing: it counts only where the command can
    # be in no folder that is in one.
    my ($in_repo, $nowhere);
    for my $f (@{$s->{dir}{alts}}) {
      my ($here, $why) = resolve($f);
      my $r;
      if (defined $here) {
        $r = record_of($here) || made_record($here);
        if (!$r) { $nowhere = "it would run in $here, which is not a git repository" unless defined $nowhere; next }
      } else {
        $r = defined $f->{why} ? undef : made_record($f->{at});
        if (!$r) { $unknown = $why unless defined $unknown; $in_repo = 1; next }
      }
      $in_repo = 1;
      # A repo with no origin and nothing recorded, which the command gives an origin under a
      # listed owner, counts as that owner's from there on.
      if (!$r->{remotes} && $r->{status} eq '' && !defined $r->{origin}) {
        my $new = given($r, 'origin', $f->{at});
        my ($owner, $slug) = owner_slug($new);
        $r = { %$r, status => 'no', presumed => 1, origin => $new, slug => $slug } if $owner ne '' && $own{$owner};
      }

      if ($s->{subtree} && !defined $s->{remote}) { $unknown = 'it is a subtree push that names no repo' unless defined $unknown; next }
      next if $s->{kind} eq 'push' && !$s->{subtree} && stays_here($s, $r, $f->{at}, $here);

      # A repo that counts as "no" only through its origin's owner says nothing about a push
      # sent to some other remote; neither does any record about a subtree push, which goes to
      # a repo of its own.
      my $rm = $s->{remote};
      if ($s->{kind} eq 'push' && !$s->{subtree} && $r->{presumed}) {
        # The owner of the origin, as the repo stands when the guard runs, says nothing once
        # the command has changed the settings that decide where a push goes.
        if ($s->{configured}) { $unknown = "it changes the settings of $r->{repo} that decide where a push goes" unless defined $unknown; next }
        if (!defined $rm) {
          # No remote is named: with more than one to choose from, the push goes where the
          # branch is set to push, which need not be origin.
          my %names = map { $_ => 1 } $r->{remotes} ? keys %{$r->{remotes}}
            : ((split /\n/, do { my $all = git_out('-C', $r->{main}, 'remote'); defined $all ? $all : '' }), keys %{$added{$r->{main}} || {}});
          my @names = keys %names;
          if (@names > 1) {
            if ($s->{switched}) { $unknown = "it pushes from $r->{repo}, which has more than one remote, without naming one, after a command that may change where the branch pushes" unless defined $unknown; next }
            my $to = default_remote($r, $here);
            $rm = { text => $to, dyn => '', raw => $to } if $to ne 'origin';
          }
          # An origin the command itself has given an address is judged by that address.
          $rm = { text => 'origin', dyn => '', raw => 'origin' } if !defined $rm && defined given($r, 'origin', $f->{at});
        }
      }
      if ($s->{kind} eq 'push' && ($r->{presumed} || $s->{subtree}) && defined $rm) {
        if ($rm->{dyn} ne '') { $unknown = 'it names the remote through a shell variable (' . brief(raw($rm)) . ')' unless defined $unknown; next }
        my $t = $rm->{text};
        my $local = $t =~ m{^(?:/|\.\.?/|~|file:)} || on_drive($t);
        next if $s->{subtree} && $local;
        if (($t ne 'origin' || defined given($r, 'origin', $f->{at})) && !$local) {
          my $addr = $t =~ m{[:/]} ? $t : remote_url($r, $t, $f->{at});
          my ($owner) = owner_slug($addr);
          if ($owner eq '' || !$own{$owner}) {
            my $new = $t =~ m{[:/]} ? undef : given($r, $t, $f->{at});
            my $which = $t =~ m{[:/]} ? "a repo given by its address, which is not the origin of $r->{repo}"
              : !defined $new ? "the remote $t, which is not the origin of $r->{repo}"
              : $new eq '' ? "the remote $t, whose address it changes in a way that cannot be followed"
              : "the remote $t, which it points at another repo first";
            $unknown = "it pushes to $which, and nothing is recorded for that repo" unless defined $unknown;
            next;
          }
          next if $s->{subtree};
        }
      }

      if ($r->{status} eq 'yes') { $yes = $r->{repo} unless defined $yes }
      elsif ($r->{status} eq 'no') { $post = { %$r, branches => $s->{branches} } if $s->{kind} eq 'push' && !$s->{subtree} && !defined $post }
      elsif (!defined $missing) { ($missing, $missing_md) = ($r->{repo}, $r->{md}) }
    }
    $unknown = $nowhere if defined $nowhere && !$in_repo && !defined $unknown;
  }
  $unknown = "it holds more than $MAX pushes, too many to follow one by one" if $many && !defined $unknown;

  if ($mode eq 'post') {
    # The first `git push` in the command that went to a repo counting as "no".
    exit 10 unless defined $post;
    print join("\n", $post->{dir}, $post->{md}, $post->{common}, join(' ', @{$post->{branches}})), "\n" or fail('could not write its answer');
    close(STDOUT) or fail('could not write its answer');
    exit 11;
  }

  exit 10 unless defined $unknown || defined $yes || defined $missing;

  my $scope = ($many ? 'more than ' : '') . "$pushes push / $ready ready-for-review in this command";
  $scope = 'its pushes were not counted' unless @sites;
  $scope .= ', inside a loop: may hit several PRs' if $inloop;
  my @say;
  push @say, "$yes auto-reviews on push: every push to a branch with an open PR buys a full bot review of the whole PR ($scope). One push per PR per round; no multi-PR sweeps without asking." if defined $yes;
  push @say, "Cannot tell which repo this command pushes to: $unknown ($scope). If that repo auto-reviews on push, every push to a branch with an open PR buys a full bot review of the whole PR." if defined $unknown;
  push @say, "Auto-review on push is not recorded for $missing ($scope). Before pushing: check recent PR timelines for bot review requests within ~60s of a push, confirm with the user, then add 'Auto-review on push: yes' or 'no' to $missing_md (excluded via .git/info/exclude)." if defined $missing;

  # An answer that cannot be written is no answer: the call is blocked instead.
  print STDOUT answer('ask', join ' ', @say) or fail('could not write its answer');
  close(STDOUT) or fail('could not write its answer');
  exit 11;
}
