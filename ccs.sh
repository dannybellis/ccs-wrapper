# ccs — pair a named tmux session with a Claude Code session.
#
#   ccs <name>    attach to tmux session <name>, or create it and, inside it:
#                   - resume the Claude session called <name> in this
#                     directory (whether or not ccs started it), or
#                   - start a new Claude session called <name>
#   ccs -r <id>   resume any session by ID (the first few characters from
#                 ccs --ls are enough), in the directory it belongs to
#   ccs --ls      pick one of your Claude sessions with fzf and resume it
#                 (Esc starts nothing). Without fzf, or when piped, it just
#                 lists them, newest first.
#   ccs --usage   show your 5-hour, weekly and Fable usage (Claude account
#                 logins only)
#   ccs --help
#
# --ls, -r, --usage and finding sessions ccs didn't start need jq; --usage
# also needs curl. The transcript-reading logic and its speed-ups are adapted
# from list_claude_sessions.sh, and --usage from cc_usage.sh.

_ccs_help() {
  echo "usage: ccs <name>     open/create a tmux + Claude session called <name>"
  echo "       ccs -r <id>    resume any session by ID (prefix from ccs --ls is enough)"
  echo "       ccs --ls       pick a session to resume (fzf), or list them if piped / no fzf"
  echo "       ccs --usage    show your 5-hour, weekly and Fable usage"
}

_ccs_claude_dir() { echo "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; }

# Where ccs remembers the sessions it created (id <TAB> name <TAB> dir).
_ccs_registry() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/ccs/sessions.tsv"; }

# Stable UUID (v5-shaped) derived from directory + name.
_ccs_id() {
  local h
  h=$(printf '%s\0%s' "$1" "$2" |
      { command -v sha1sum >/dev/null && sha1sum || shasum -a 1; } | cut -c1-32)
  echo "${h:0:8}-${h:8:4}-5${h:13:3}-$(printf '%x' $(( (0x${h:16:1} & 3) | 8 )))${h:17:3}-${h:20:12}"
}

# Claude Code keeps transcripts at ~/.claude/projects/<dir, non-alphanumerics as ->/<id>.jsonl
_ccs_project()    { echo "$(_ccs_claude_dir)/projects/${1//[^[:alnum:]]/-}"; }
_ccs_transcript() { echo "$(_ccs_project "$1")/$2.jsonl"; }

_ccs_tmux_name() { echo "${1//[.:]/_}"; }   # tmux names can't contain '.' or ':'

_ccs_register() {   # id name dir
  local reg; reg=$(_ccs_registry)
  mkdir -p "$(dirname "$reg")"
  command grep -q "^$1	" "$reg" 2>/dev/null || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$reg"
}

# "mtime path" for every file, in one call (GNU or BSD stat).
_ccs_stat() {
  if stat -c %Y / >/dev/null 2>&1; then
    stat -c '%Y %n' -- "$@" 2>/dev/null
  else
    stat -f '%m %N' -- "$@" 2>/dev/null
  fi
}

_ccs_need_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  echo "ccs: this needs jq (brew install jq / sudo apt install jq)" >&2
  return 1
}

# --- Reading transcripts -----------------------------------------------------

# Shared jq helpers.
_CCS_JQ_DEFS='
# "user" records Claude Code writes itself rather than the user typing them:
# local-command caveats/output, bash-mode (!cmd) echo, and injected reminders.
def noise: [
  "<local-command-caveat>", "<local-command-stdout>", "<local-command-stderr>",
  "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<system-reminder>"
];

def trim_ws: sub("^\\s+"; "") | sub("\\s+$"; "");
def parse: try fromjson catch null;

# Text of a user record, or "" if it has none (e.g. tool results).
def text_of:
  (if (.message | type) == "object" then .message.content else "" end) as $c
  | if ($c | type) == "string" then ($c | trim_ws)
    elif ($c | type) == "array" then
      ([ $c[] | objects | select(.type == "text") | (.text // "" | trim_ws) | select(. != "") ] | first)
      // (if any($c[]; type == "object" and .type == "image") then "[image]" else "" end)
    else "" end;

# "/name args" if the text is a slash-command record, else null.
def slash_command:
  ([ capture("<command-name>(?<n>[\\s\\S]*?)</command-name>") ] | first) as $name
  | if $name == null then null
    else
      ($name.n | trim_ws | if startswith("/") then . else "/" + . end) as $n
      | (([ capture("<command-args>(?<a>[\\s\\S]*?)</command-args>") ] | first | .a // "") | trim_ws) as $a
      | ($n + " " + $a | trim_ws)
    end;

# Session name carried by a record (a name you set, or a summary), or null.
def title_of:
  if .type == "custom-title" or .type == "summary" or has("customTitle") or has("summary")
  then [.customTitle, .title, .summary] | map(select(type == "string" and . != "")) | first
  else null end;

# A name you set (ccs, -n, /rename), or null. Only these are resumable by name.
def custom_title:
  if .type == "custom-title" or has("customTitle")
  then [.customTitle, .title] | map(select(type == "string" and . != "")) | first
  else null end;

# First-prompt detection, fed records in order with step($record).
# pending: a slash command not yet classified. Local ones (/model, /resume,
# ...) get no reply from Claude; skills and custom commands do.
def start: {prompt: null, pending: null, skip: false};
def decided: .prompt != null or .skip;
def step($d):
  if decided then .
  elif $d.type == "assistant" then
    (if .pending != null
        and ((if ($d.message | type) == "object" then $d.message.model else null end) != "<synthetic>")
     then .prompt = .pending else . end)
  elif $d.type != "user" or $d.isMeta then .
  elif $d.isSidechain then .skip = true   # subagent transcript
  else
    ($d | text_of) as $t
    | if $t == "" or any(noise[] as $p | $t | startswith($p); .) then .
      elif ($t | startswith("<teammate-message")) then .skip = true   # opened by a team lead
      else
        ($t | slash_command) as $cmd
        | if $cmd != null then .pending = $cmd else .prompt = $t end
      end
  end;

def short: if length > 40 then .[0:37] + "..." else . end;

# Output row for a finished detection state, or empty if the session is
# skipped or has nothing you typed:
#   id  last-used  kind  label  dir  name-matches  project-folder  dir-confirmed
# kind: "name" (resumable by name), "summary" or "prompt" (your first message).
# $m: id, proj (folder name), mtime, name, title, dirs (candidate working dirs).
# A dir is confirmed when it maps to the project folder the file is in.
def row($m):
  if .skip then empty
  else
    ($m.dirs | map(strings | select(gsub("[^A-Za-z0-9]"; "-") == $m.proj)) | first) as $here
    | (if $m.title != null then ["name", $m.title]
       elif $m.name != null then ["summary", "\"" + ($m.name | short) + "\""]
       elif .prompt != null then
         ["prompt", "\"" + ([.prompt | splits("\\s+")] | map(select(. != "")) | join(" ") | short) + "\""]
       else empty end)
    | [$m.id, ($m.mtime | strflocaltime("%Y-%m-%d %H:%M")), .[0], .[1],
       ($here // ($m.dirs | map(strings) | first) // "-"),
       (if $want != "" and .[0] == "name" and .[1] == $want then "1" else "0" end),
       $m.proj, (if $here == null then "0" else "1" end)]
    | @tsv
  end;
'

# Input sections: "@@REG" + the ccs registry; "@@STAT" + "mtime path" lines;
# for each file "@@FILE <path>", its first lines, and "@@MORE" if it has more;
# then "@@TITLES" + grep -H output ("<path>:<line>") of every line that might
# name a session. Prints a row per file in order, or "@@FULL<TAB>path<TAB>meta"
# for files whose first prompt wasn't settled in the window.
_CCS_JQ_FAST='
def finish: if .cur != null then .st[.cur.path] = .cur | .cur = null else . end;

reduce inputs as $line (
  {mode: null, order: [], st: {}, names: {}, titles: {}, mtime: {}, reg: {}, cur: null};
  if .mode == "titles" then
    ($line | split(".jsonl:")) as $parts
    | if ($parts | length) < 2 then .
      else
        ($parts[0] + ".jsonl") as $p
        | ($parts[1:] | join(".jsonl:") | parse) as $d
        | if ($d | type) != "object" then .
          else
            ($d | title_of) as $n | ($d | custom_title) as $t
            | (if $n != null then .names[$p] = $n else . end)
            | (if $t != null then .titles[$p] = $t else . end)
          end
      end
  elif $line == "@@TITLES" then finish | .mode = "titles"
  elif ($line | startswith("@@FILE ")) then
    finish | .mode = "file" | ($line[7:]) as $p | .order += [$p]
    | .cur = (start + {path: $p, more: false, cwd_first: null, cwd_last: null})
  elif $line == "@@MORE" then .cur.more = true
  elif $line == "@@REG" or $line == "@@STAT" then .mode = $line
  elif .mode == "@@REG" then
    ($line | split("\t")) as $f
    | if ($f | length) >= 3 then .reg[$f[0]] = {name: $f[1], dir: ($f[2:] | join("\t"))} else . end
  elif .mode == "@@STAT" then
    ($line | index(" ")) as $i
    | if $i == null then . else .mtime[$line[$i + 1:]] = ($line[:$i] | tonumber? // 0) end
  elif (.cur | decided) then .   # rest of the window is not needed
  else
    ($line | parse) as $d
    | if ($d | type) != "object" then .
      else .cur |= ((if ($d.cwd | type) == "string" and $d.cwd != "" then
                       .cwd_last = $d.cwd | .cwd_first //= $d.cwd
                     else . end)
                    | step($d))
      end
  end
)
| finish
| . as $all
| $all.order[] as $p
| $all.st[$p] as $s
| ($p | split("/")) as $seg
| ($seg[-1] | rtrimstr(".jsonl")) as $id
| {id: $id, proj: $seg[-2], mtime: ($all.mtime[$p] // 0),
   name: $all.names[$p], title: ($all.titles[$p] // $all.reg[$id].name),
   dirs: [$s.cwd_last, $s.cwd_first, $all.reg[$id].dir]} as $m
| if ($s | decided) or ($s.more | not) then $s | row($m)
  else "@@FULL\t\($p)\t\($m | tojson)" end
'

# Fallback for one file whose first prompt was not settled in the window:
# read records from the top only until it is. $m comes from the fast pass.
_CCS_JQ_FULL='
(first(foreach (inputs | parse | objects) as $d (start; step($d); select(decided))) // start)
| row($m)
'

# Recent prompts you typed, for the picker's preview. Fed the end of a transcript.
_CCS_JQ_PREVIEW='
[inputs | parse | objects
 | select(.type == "user" and (.isMeta | not) and (.isSidechain | not))
 | text_of as $t
 | select($t != "" and (any(noise[] as $p | $t | startswith($p); .) | not)
          and ($t | startswith("<teammate-message") | not)
          and ($t | startswith("[Request interrupted") | not))
 | ($t | slash_command) // $t]
| if length == 0 then "No prompts in the recent part of this session."
  else "Recent prompts:\n\n"
       + (.[-8:] | map("• " + (gsub("\\s+"; " ") | if length > 300 then .[0:297] + "..." else . end))
          | join("\n\n"))
  end
'

# _ccs_scan <name-to-match> <transcript>...
# Prints, newest first:
#   id <TAB> last-used <TAB> kind <TAB> label <TAB> dir <TAB> match <TAB> project-folder
_ccs_scan() {
  local want="$1"; shift
  [ $# -gt 0 ] || return 0
  local files=() f line id last kind label dir match proj ok base
  while IFS= read -r f; do files+=("$f"); done < <(command ls -t -- "$@" 2>/dev/null)
  [ ${#files[@]} -gt 0 ] || return 0
  base="$(_ccs_claude_dir)/projects"

  {
    echo "@@REG";  command cat "$(_ccs_registry)" 2>/dev/null
    echo "@@STAT"; _ccs_stat "${files[@]}"
    # Window: the first 20 user/assistant records of each file (other record
    # types never affect the first prompt, so they are not sent).
    LC_ALL=C awk -v n=20 '
      FNR == 1 { print "@@FILE " FILENAME; k = 0 }
      /"type": *"(user|assistant)"/ {
        if (++k > n) { print "@@MORE"; nextfile }
        print
      }
    ' "${files[@]}"
    echo "@@TITLES"
    # Superset of rename records; jq keeps only real ones.
    LC_ALL=C command grep -aFH -e '"customTitle"' -e '"custom-title"' -e '"summary"' -- "${files[@]}"
  } | jq -nRr --arg want "$want" "$_CCS_JQ_DEFS $_CCS_JQ_FAST" |
  while IFS='	' read -r id last kind label dir match proj ok; do
    if [ "$id" = "@@FULL" ]; then   # fields are: @@FULL path meta
      line=$(jq -nRr --arg want "$want" --argjson m "$kind" \
             "$_CCS_JQ_DEFS $_CCS_JQ_FULL" < "$last" 2>/dev/null)
      [ -n "$line" ] || continue
      IFS='	' read -r id last kind label dir match proj ok <<< "$line"
    fi
    if [ "$ok" = 0 ]; then
      # No working dir from the window maps to this project folder (e.g. the
      # session was moved with /cd), so look through the rest of the file.
      dir=$(LC_ALL=C command grep -ao '"cwd":"[^"\\]*"' "$base/$proj/$id.jsonl" 2>/dev/null | uniq |
            jq -nRr --arg proj "$proj" --arg d "$dir" \
              '[inputs | "{" + . + "}" | fromjson? | .cwd | select(gsub("[^A-Za-z0-9]"; "-") == $proj)]
               | last // $d')
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$last" "$kind" "$label" "$dir" "$match" "$proj"
  done
}

# IDs of sessions in this directory whose name is exactly $1, newest first.
_ccs_find_named() {
  if ! command -v jq >/dev/null 2>&1; then
    echo "ccs: jq not found, so only sessions ccs started can be resumed by name" >&2
    return 0
  fi
  local dir f files=()
  dir=$(_ccs_project "$PWD")
  case "$1" in
    # names with " or \ are escaped inside the file, so check every file
    *'"'*|*'\'*) for f in "$dir"/*.jsonl; do [ -f "$f" ] && files+=("$f"); done ;;
    # otherwise only files that contain the name at all
    *) while IFS= read -r f; do files+=("$f"); done \
         < <(LC_ALL=C command grep -lF -- "$1" "$dir"/*.jsonl 2>/dev/null) ;;
  esac
  [ ${#files[@]} -gt 0 ] || return 0
  _ccs_scan "$1" "${files[@]}" | awk -F'\t' '$6 == "1" { print $1 }'
}

# --- Plan usage (adapted from cc_usage.sh) ------------------------------------

# Newer responses put live data in a "limits" array (kind: session / weekly_all /
# weekly_scoped); older ones use flat five_hour / seven_day keys. Try both.
# Reset times are shown in your local time zone.
_CCS_JQ_USAGE='
  def pct: if . == null then "n/a" else "\(. * 10 | round / 10)%" end;
  def rpad(n): . + (" " * (n - length));

  # resets_at -> unix seconds. Accepts ISO 8601 with optional fractional seconds
  # and a Z or +HH:MM offset, or a unix timestamp in seconds or milliseconds.
  def epoch:
    if type == "number" then (if . > 1e12 then . / 1000 else . end)
    elif type == "string" then
      [capture("^(?<dt>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.[0-9]+)?(?<tz>Z|[+-][0-9]{2}:?[0-9]{2})?$")][0] as $m
      | if $m == null then null else
          ($m.tz // "Z") as $tz
          | ($m.dt + "Z" | fromdateiso8601)
            - (if $tz == "Z" then 0
               else (($tz[1:3] | tonumber) * 3600 + ($tz[-2:] | tonumber) * 60)
                    * (if $tz[0:1] == "-" then -1 else 1 end)
               end)
        end
    else null end;

  # seconds -> "4d 12h", "2h 13m", "5m" (rounded up to the minute)
  def dur:
    if . <= 0 then "now" else
      (. / 60 | ceil) as $m
      | ($m / 1440 | floor) as $d | ($m % 1440 / 60 | floor) as $h | ($m % 60) as $mi
      | if $d > 0 then "in \($d)d \($h)h" elif $h > 0 then "in \($h)h \($mi)m" else "in \($mi)m" end
    end;

  def norm: if . == null then null else {pct: (.percent // .utilization), reset: .resets_at} end;

  (.limits // []) as $l
  | def pick(f): [$l[] | select(f)][0];
    def row(name; x):
      (x | norm) as $r
      | (($r.reset // null) | epoch) as $t
      | ((name + ":") | rpad(9))
        + (($r.pct | pct) | rpad(7))
        + (if $t == null then ""
           else "resets \($t | strflocaltime("%a %d %b %H:%M"))  (\($t - now | dur))" end)
      | sub(" +$"; "");

  row("5-hour"; pick(.kind == "session")    // .five_hour),
  row("Weekly"; pick(.kind == "weekly_all") // .seven_day),
  row("Fable";  pick(.kind == "weekly_scoped"
                     and ((.scope.model.display_name // "") | test("fable"; "i"))))
'

# Prints your 5-hour, weekly and Fable usage without launching claude.
_ccs_plan_usage() {
  _ccs_need_jq || return
  command -v curl >/dev/null 2>&1 || { echo "ccs: --usage needs curl" >&2; return 1; }

  # Claude Code's login: in the macOS keychain, or a file elsewhere (also tried
  # on macOS if the keychain has nothing, e.g. with CLAUDE_CONFIG_DIR set).
  local creds="" token resp code
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    creds=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)
  fi
  [ -n "$creds" ] || creds=$(command cat "$(_ccs_claude_dir)/.credentials.json" 2>/dev/null)
  token=$(printf '%s' "$creds" | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null)
  if [ -z "$token" ]; then
    echo "ccs: no Claude login found. Run claude and log in with your Claude account" \
         "(usage limits apply to Claude plans, not API keys)." >&2
    return 1
  fi

  # The token reaches curl on stdin, so it never appears in the process list.
  resp=$(printf 'Authorization: Bearer %s\n' "$token" |
         curl -s --max-time 15 -w '\n%{http_code}' -H @- \
              -H "anthropic-beta: oauth-2025-04-20" \
              https://api.anthropic.com/api/oauth/usage)
  code=${resp##*$'\n'}
  case "$code" in
    200) ;;
    401) echo "ccs: usage request failed (HTTP 401). Run claude once to refresh your login, then try again." >&2
         return 1 ;;
    000|"") echo "ccs: couldn't reach api.anthropic.com" >&2; return 1 ;;
    *)   echo "ccs: usage request failed (HTTP $code)" >&2; return 1 ;;
  esac
  printf '%s' "${resp%$'\n'*}" | jq -r "$_CCS_JQ_USAGE"
}

# --- tmux --------------------------------------------------------------------

_ccs_attach() {
  if [ -n "${TMUX:-}" ]; then tmux switch-client -t "=$1"; else tmux attach-session -t "=$1"; fi
}

_ccs_start() {   # tmux-name dir command
  tmux new-session -d -s "$1" -c "$2"
  tmux send-keys -t "=$1:" "$3" Enter
  _ccs_attach "$1"
}

# Path a tmux session was started in, or nothing if it doesn't exist.
_ccs_tmux_path() {
  tmux list-sessions -F '#{session_name}:#{session_path}' 2>/dev/null |
    awk -v n="$1" 'index($0, n ":") == 1 { print substr($0, length(n) + 2); exit }'
}

# --- Commands ----------------------------------------------------------------

# _ccs_table <with-ids> <rows>: aligned table. With ids=1 each line is prefixed
# with "<id> TAB <transcript> TAB" for the picker (which shows only the table).
_ccs_table() {
  printf '%s' "$2" | awk -F'\t' -v ids="$1" '
    { for (i = 1; i <= 7; i++) { c[NR, i] = $i; if (i <= 5 && length($i) > w[i]) w[i] = length($i) } }
    END {
      split("NAME ID TMUX LAST_USED DIR", h, " "); h[4] = "LAST USED"
      for (i = 1; i <= 4; i++) if (length(h[i]) > w[i]) w[i] = length(h[i])
      fmt = "%-" w[1] "s  %-" w[2] "s  %-" w[3] "s  %-" w[4] "s  %s\n"
      if (ids) printf "\t\t"
      printf fmt, h[1], h[2], h[3], h[4], h[5]
      for (r = 1; r <= NR; r++) {
        if (ids) printf "%s\t%s\t", c[r,6], c[r,7]
        printf fmt, c[r,1], c[r,2], c[r,3], c[r,4], c[r,5]
      }
    }'
}

# Pick a session with fzf and resume it. Esc / Ctrl-C starts nothing.
_ccs_pick() {
  local pick
  pick=$(_ccs_table 1 "$1" |
         _CCS_PREVIEW="$_CCS_JQ_DEFS $_CCS_JQ_PREVIEW" fzf \
           --delimiter=$'\t' --with-nth=3.. --header-lines=1 \
           --reverse --height=80% --tiebreak=index --prompt='resume> ' \
           --preview='printf "%s\n\n" {1}; tail -n 2000 {2} | jq -nRr --arg want "" "$_CCS_PREVIEW"' \
           --preview-window=down:45%:wrap) || return 0
  _ccs_resume_id "${pick%%$'\t'*}"
}

_ccs_ls() {
  _ccs_need_jq || return
  local base; base="$(_ccs_claude_dir)/projects"
  # "attached:name:path" — tmux names can't contain ':' and tmux mangles tabs in output.
  local sessions
  sessions=$(tmux list-sessions -F '#{session_attached}:#{session_name}:#{session_path}' 2>/dev/null)
  sessions=$'\n'"$sessions"$'\n'

  local id last kind label dir proj tn n tstate shown rows=""
  while IFS='	' read -r id last kind label dir _ proj; do
    # ccs runs named sessions in tmux under their name (or short ID if the name
    # was taken), others under their short ID
    tn=${id:0:8}; [ "$kind" = name ] && tn=${label//[.:]/_}
    tstate="-"
    for n in "$tn" "${id:0:8}"; do
      case "$sessions" in
        *$'\n'0:"$n:$dir"$'\n'*) tstate=running ;;
        *:"$n:$dir"$'\n'*)       tstate=attached ;;
      esac
      [ "$tstate" = "-" ] || break
    done
    shown=$dir
    case "$dir" in "$HOME"|"$HOME"/*) shown="~${dir#"$HOME"}" ;; esac
    rows+="$label	${id:0:8}	$tstate	$last	$shown	$id	$base/$proj/$id.jsonl"$'\n'
  done < <(_ccs_scan "" "$base"/*/*.jsonl)

  [ -n "$rows" ] || { echo "No Claude sessions found."; return 0; }

  # In a terminal with fzf installed: pick one to resume. Otherwise (no fzf,
  # or piped, e.g. ccs --ls | grep foo): print the list.
  if [ -t 0 ] && [ -t 1 ] && command -v fzf >/dev/null 2>&1; then
    _ccs_pick "$rows"
  else
    _ccs_table 0 "$rows"
  fi
}

_ccs_resume_id() {
  _ccs_need_jq || return
  local want="$1" prefix
  case "$want" in
    ""|*[!0-9a-fA-F-]*) echo "ccs: '$want' isn't a session ID (see ccs --ls)" >&2; return 1 ;;
  esac
  [ ${#want} -ge 4 ] || { echo "ccs: give at least 4 characters of the ID" >&2; return 1; }
  prefix=$(printf '%s' "$want" | tr 'A-F' 'a-f')

  local rows
  rows=$(_ccs_scan "" "$(_ccs_claude_dir)"/projects/*/"$prefix"*.jsonl)
  case "$rows" in
    "") echo "ccs: no session matches '$want' (see ccs --ls)" >&2; return 1 ;;
    *$'\n'*) echo "ccs: '$want' matches more than one session; give more of the ID:" >&2
             printf '%s\n' "$rows" | cut -f1 >&2; return 1 ;;
  esac

  local id last kind label dir tname tpath
  IFS='	' read -r id last kind label dir _ <<< "$rows"
  if [ "$dir" = "-" ]; then
    echo "ccs: can't tell which directory session $id belongs to" >&2; return 1
  fi
  [ -d "$dir" ] || { echo "ccs: session $id belongs to $dir, which no longer exists" >&2; return 1; }

  tname=${id:0:8}; [ "$kind" = name ] && tname=$(_ccs_tmux_name "$label")
  tpath=$(_ccs_tmux_path "$tname")
  # A tmux session with this name in another directory is a different session.
  if [ -n "$tpath" ] && [ "$tpath" != "$dir" ]; then
    tname=${id:0:8}; tpath=$(_ccs_tmux_path "$tname")
  fi
  if [ -n "$tpath" ]; then _ccs_attach "$tname"; else _ccs_start "$tname" "$dir" "claude --resume $id"; fi
}

ccs() {
  local name="${1:-}"
  case "$name" in
    --ls|-l)        _ccs_ls; return ;;
    -r|--resume)    _ccs_resume_id "${2:-}"; return ;;
    --usage|-u)     _ccs_plan_usage; return ;;
    -h|--help|"")   _ccs_help; [ -n "$name" ]; return ;;
    -*) echo "ccs: unknown option '$name' (try ccs --help)" >&2; return 1 ;;
  esac
  case "$name" in *$'\t'*|*$'\n'*) echo "ccs: name can't contain tabs or newlines" >&2; return 1 ;; esac

  local tname; tname=$(_ccs_tmux_name "$name")
  if tmux has-session -t "=$tname" 2>/dev/null; then _ccs_attach "$tname"; return; fi

  local id cmd found=""
  id=$(_ccs_id "$PWD" "$name")
  if [ -f "$(_ccs_transcript "$PWD" "$id")" ]; then
    cmd="claude --resume $id"                          # started by ccs
  else
    found=$(_ccs_find_named "$name")                   # named some other way
    case "$found" in
      "")      cmd="claude --session-id $id --name $(printf '%q' "$name")" ;;
      *$'\n'*) cmd="claude --resume $(printf '%q' "$name")" ;;  # several: Claude's picker asks
      *)       cmd="claude --resume $found" ;;
    esac
  fi
  [ -n "$found" ] || _ccs_register "$id" "$name" "$PWD"
  _ccs_start "$tname" "$PWD" "$cmd"
}
