#!/bin/bash

echo SERVER STARTING!

ACTION=/aq2server/action
MAPS=$ACTION/maps
# Cache lives inside the maps volume so it survives `docker compose up -d --force-recreate`.
# Delete $CACHE/verified to force a full CRC pass on next start.
CACHE=$MAPS/.cache
baseUrl="http://gameassets.aqtiongame.com/action"
mkdir -p "$MAPS" "$CACHE" "$ACTION/map_overrides"

# fetch URL DEST
# Conditional GET: only downloads if the remote Last-Modified is newer than DEST's mtime
# (-R stamps DEST with the server's Last-Modified, so the next -z compares like for like).
# Returns 0 = updated, 1 = unchanged (304), 2 = failed (existing DEST is kept).
fetch () {
    local url=$1 dest=$2 tmp="$2.part.$$" code
    local cond=()
    [ -s "$dest" ] && cond=(-z "$dest")
    code=$(curl -sS -g -R -o "$tmp" -w '%{http_code}' "${cond[@]}" "$url")
    case "$code" in
        200) mv -f "$tmp" "$dest"; echo "Updated   $(basename "$dest")"; return 0 ;;
        304) rm -f "$tmp";         echo "Unchanged $(basename "$dest")"; return 1 ;;
        *)   rm -f "$tmp";         echo "WARNING: $url -> HTTP ${code:-error}, keeping local copy"; return 2 ;;
    esac
}

## Control files
fetch "${baseUrl}/server/fullmaplist_crc.ini" "$CACHE/fullmaplist_crc.ini"
cp -f "$CACHE/fullmaplist_crc.ini" "$ACTION/fullmaplist_crc.ini"

if [ "$FULLMAPS" == "TRUE" ]; then
  # Extract just the map names from fullmaplist_crc.ini for maplist.ini (remove .bsp extension)
  awk '{if ($3 != "") { sub(/\.bsp$/, "", $3); print $3 }}' "$ACTION/fullmaplist_crc.ini" > "$ACTION/maplist.ini"
  fetch "${baseUrl}/server/mapoverridelist.ini" "$CACHE/mapoverridelist.ini"
  fetch "${baseUrl}/server/entoverridelist.ini" "$CACHE/entoverridelist.ini"
  cp -f "$CACHE/mapoverridelist.ini" "$CACHE/entoverridelist.ini" "$ACTION/" 2>/dev/null
else
  > "$ACTION/maplist.ini"
  IFS=',' read -r -a rotation <<< "$ROTATION"
  for map in "${rotation[@]}"
  do
    echo $map >> "$ACTION/maplist.ini"
  done
fi

## Map sync
# Skipped entirely when the CRC list + maplist are identical to the last successful pass.
# flock makes it safe for several containers to share one maps volume.
(
  flock 9
  sig=$(cat "$ACTION/fullmaplist_crc.ini" "$ACTION/maplist.ini" | md5sum | cut -d' ' -f1)

  if [ -f "$CACHE/verified" ] && [ "$(cat "$CACHE/verified")" == "$sig" ]; then
    echo "Map list unchanged since last verify; skipping CRC pass."
    exit 0
  fi

  # Cold-start bulk seed: no .bsp files yet -> grab the whole server pack in one go.
  if [ "$FULLMAPS" == "TRUE" ] && [ -z "$(find "$MAPS" -maxdepth 1 -name '*.bsp' -print -quit)" ]; then
    echo "Cold start detected: fetching full server map pack..."
    if curl -fsS -o "$CACHE/uberpak_server.pkz" "https://aq2world.s3.amazonaws.com/files/uberpak_server.pkz"; then
      unzip -oq "$CACHE/uberpak_server.pkz" 'maps/*.bsp' -d "$ACTION/"
      echo "Map pack extracted."
    else
      echo "Map pack download failed; falling back to per-map download."
    fi
    rm -f "$CACHE/uberpak_server.pkz"
  fi

  echo "Verifying map CRCs..."
  cd "$MAPS" || exit 1
  mapfile -t want < <(awk 'NF{print $1".bsp"}' "$ACTION/maplist.ini")
  have=()
  for f in "${want[@]}"; do [ -f "$f" ] && have+=("$f"); done

  # One cksum process for all maps instead of one per map
  if [ ${#have[@]} -gt 0 ]; then cksum -- "${have[@]}"; fi > "$CACHE/actual.crc"

  # Missing maps, plus maps whose CRC differs from the list (maps not in the list are left alone)
  awk 'FILENAME==ARGV[1] { if ($3 != "") ref[$3]=$1; next }
       FILENAME==ARGV[2] { got[$3]=$1; next }
       NF { f=$1".bsp"
            if (!(f in got)) print f
            else if ((f in ref) && got[f] != ref[f]) print f }' \
      "$ACTION/fullmaplist_crc.ini" "$CACHE/actual.crc" "$ACTION/maplist.ini" > "$CACHE/todo"

  n=$(grep -c . "$CACHE/todo")
  ok=1
  if [ "$n" -gt 0 ]; then
    echo "Downloading $n map(s): $(tr '\n' ' ' < "$CACHE/todo")"
    xargs -r -d '\n' -P 8 -n 1 sh -c \
      'curl -fsS -g -o "$1.part" "$0/maps/$1" && mv -f "$1.part" "$1" || { rm -f "$1.part"; echo "FAILED: $1"; exit 1; }' \
      "$baseUrl" < "$CACHE/todo" || ok=0
  fi

  if [ "$ok" == 1 ]; then
    echo "$sig" > "$CACHE/verified"
    echo "Maps OK (${#want[@]} in list, $n downloaded)."
  else
    rm -f "$CACHE/verified"
    echo "WARNING: some maps failed to download; full CRC pass will run again next start."
  fi
) 9>"$CACHE/lock"

# Map overrides
if [ -f "$ACTION/mapoverridelist.ini" ]; then
cat "$ACTION/mapoverridelist.ini" | while read mapo
do
    if [ -f "/aq2server/action/map_overrides/${mapo}.bsp.override" ]; then
        echo "Map $mapo override exists."
    else
       wget -q "${baseUrl}/map_overrides/${mapo}.bsp.override" -O "/aq2server/action/map_overrides/${mapo}.bsp.override"
    fi
done
fi
# End map overrides

# Ent overrides
if [ -f "$ACTION/entoverridelist.ini" ]; then
cat "$ACTION/entoverridelist.ini" | while read mape
do
    if [ -f "/aq2server/action/map_overrides/${mape}.ent" ]; then
        echo "Ent $mape override exists."
    else
       wget -q "${baseUrl}/ents/${mape}.ent" -O "/aq2server/action/map_overrides/${mape}.ent"
    fi
done
fi
# End ent downloads

# ## Download the latest Espionage scenes
# wget --timestamping "${baseUrl}/server/fullscenelist.ini" -O "/aq2server/action/scenelist.ini"

# ## `aqtion` branch has the latest scenes.  Not using Amazon S3 because it caches files and doesn't always get the latest.
# scenebaseUrl="https://raw.githubusercontent.com/actionquake/aq2-tng/aqtion/action"

# cat /aq2server/action/scenelist.ini | while read scene
# do
#   wget -q --timestamping "${scenebaseUrl}/tng/${scene}.esp" -O "/aq2server/action/tng/${scene}.esp"
# done

## Espionage/Domination/CTF files and bot navmeshes.
# Zips are cached in the maps volume and only re-downloaded when changed on the CDN;
# extraction is always done since the target lives in the (fresh) container layer.
fetch "${baseUrl}/tng/tng.zip" "$CACHE/tng.zip"
[ -f "$CACHE/tng.zip" ] && unzip -oq "$CACHE/tng.zip" -d "$ACTION/"

fetch "${baseUrl}/bots/navmesh.zip" "$CACHE/navmesh.zip"
[ -f "$CACHE/navmesh.zip" ] && unzip -oq "$CACHE/navmesh.zip" -d "$ACTION/"

## Adapt this for other models skins once true_hitbox supports them
# Don't download skins for now, this was just a test

# mkdir -p /aq2server/action/players/{male,female,actionmale,aqmarine,messiah,sas,sydney,terror}
# cat /aq2server/action/skinlist.ini | while read skin
# do
#     if [ -f "/aq2server/action/players/male/${skin}" ]; then
#         echo "Skin $skin exists."
#     else 
#        wget "${baseUrl}/players/male/${skin}" -O "/aq2server/action/players/male/${skin}"
#     fi
# done

# Get IP address and convert it into a decimal + port (server_id uniqueness)
# Function to get the server IP in decimal format
ip2dec () {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    printf '%d\n' "$((a * 256 ** 3 + b * 256 ** 2 + c * 256 + d))"
}

# Function to get the server IP in dotted-decimal notation
get_server_ip () {
    echo "$1"
}

# Retrieve the IP address once
server_ip=$(curl -q -s http://checkip.amazonaws.com/)

# Get the decimal representation of the IP address
decimal_ip=$(ip2dec "$server_ip")

# Sets the server_id
if [ "$decimal_ip" -gt 0 ]; then
  server_id="S${decimal_ip}${PORT}"
else
  echo "I could not find your public IP!"
  removewhitespace=$(echo ${HOSTNAME} | tr -d '[:space:]')
  server_id="S${removewhitespace}${PORT}"
fi
echo "My server_id is ${server_id}"
echo "My server_ip is ${server_ip}"

# motd.txt
echo $MOTD > /aq2server/action/motd.txt

# teamplay.ini
echo "[team1]" > /aq2server/action/teamplay.ini
echo $TEAM_1_NAME >> /aq2server/action/teamplay.ini
echo $TEAM_1_SKIN >> /aq2server/action/teamplay.ini
echo "###" >> /aq2server/action/teamplay.ini
echo "[team2]" >> /aq2server/action/teamplay.ini
echo $TEAM_2_NAME >> /aq2server/action/teamplay.ini
echo $TEAM_2_SKIN >> /aq2server/action/teamplay.ini
echo "###" >> /aq2server/action/teamplay.ini
echo "[team3]" >> /aq2server/action/teamplay.ini
echo $TEAM_3_NAME >> /aq2server/action/teamplay.ini
echo $TEAM_3_SKIN >> /aq2server/action/teamplay.ini
echo "###" >> /aq2server/action/teamplay.ini
# add map rotation to teamplay.ini
echo "[maplist]" >> /aq2server/action/teamplay.ini
IFS=',' read -r -a rotation <<< "$ROTATION"
for map in "${rotation[@]}"
do
  echo $map >> /aq2server/action/teamplay.ini
  default_map=$map
done
echo "###" >> /aq2server/action/teamplay.ini

# config.cfg
# Server settings
echo "set hostname \"${HOSTNAME}\"" > /aq2server/action/Docker.cfg
echo "set net_port $PORT" >> /aq2server/action/Docker.cfg
echo "set dedicated $DEDICATED" >> /aq2server/action/Docker.cfg
echo "set public $PUBLIC" >> /aq2server/action/Docker.cfg
echo "set maxclients $MAXCLIENTS" >> /aq2server/action/Docker.cfg
echo "set sv_reserved_slots $SV_RESERVED_SLOTS" >> /aq2server/action/Docker.cfg
echo "set sv_fps $SV_FPS" >> /aq2server/action/Docker.cfg
echo "set warmup $WARMUP" >> /aq2server/action/Docker.cfg
echo "set warmup_bots $WARMUP_BOTS" >> /aq2server/action/Docker.cfg
echo "set warmup_unready $WARMUP_UNREADY" >> /aq2server/action/Docker.cfg
echo "set use_newscore $USE_NEWSCORE" >> /aq2server/action/Docker.cfg
echo "set skipmotd $SKIPMOTD" >> /aq2server/action/Docker.cfg
echo "set motd_time $MOTD_TIME" >> /aq2server/action/Docker.cfg
echo "set radiolog $RADIOLOG" >> /aq2server/action/Docker.cfg
echo "set use_voice $USE_VOICE" >> /aq2server/action/Docker.cfg
echo "set use_ghosts $USE_GHOSTS" >> /aq2server/action/Docker.cfg
echo "setmaster $MASTER" >> /aq2server/action/Docker.cfg
echo "sets _admin $_ADMIN" >> /aq2server/action/Docker.cfg
echo "set scoreboard $SCOREBOARD" >> /aq2server/action/Docker.cfg
echo "set map_override_path $MAP_OVERRIDE" >> /aq2server/action/Docker.cfg
echo "set sv_changemapcmd \"$SV_CHANGEMAPCMD\"" >> /aq2server/action/Docker.cfg
echo "set round_begin $ROUND_BEGIN" >> /aq2server/action/Docker.cfg

# Passwords
echo "set rcon_password $RCON_PASSWORD" >> /aq2server/action/Docker.cfg
echo "set sv_password \"$SV_PASSWORD\"" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_password $SV_MVD_PASSWORD" >> /aq2server/action/Docker.cfg
echo "set sv_reserved_password \"$SV_RESERVED_PASSWORD\"" >> /aq2server/action/Docker.cfg
echo "set needpass $NEEDPASS" >> /aq2server/action/Docker.cfg

# Map rotation
echo "set actionmaps $ACTIONMAPS" >> /aq2server/action/Docker.cfg
echo "set rrot $RROT" >> /aq2server/action/Docker.cfg
echo "set vrot $VROT" >> /aq2server/action/Docker.cfg
echo "set empty_rotate $EMPTY_ROTATE" >> /aq2server/action/Docker.cfg
echo "set empty_exec \"$EMPTY_EXEC\"" >> /aq2server/action/Docker.cfg

# Lag settings
echo "set llsound $LLSOUND" >> /aq2server/action/Docker.cfg
echo "set bholelimit $BHOLELIMIT" >> /aq2server/action/Docker.cfg
echo "set bholelife $BHOLELIFE" >> /aq2server/action/Docker.cfg
echo "set splatlimit $SPLATLIMIT" >> /aq2server/action/Docker.cfg
echo "set splatlife $SPLATLIFE" >> /aq2server/action/Docker.cfg
echo "set shelloff $SHELLOFF" >> /aq2server/action/Docker.cfg
echo "set shelllimit $SHELLLIMIT" >> /aq2server/action/Docker.cfg
echo "set shelllife $SHELLLIFE" >> /aq2server/action/Docker.cfg
echo "set sv_gib $SV_GIB" >> /aq2server/action/Docker.cfg
echo "set sv_killgib $SV_KILLGIB" >> /aq2server/action/Docker.cfg
echo "set breakableglass $BREAKABLEGLASS" >> /aq2server/action/Docker.cfg
echo "set glassfragmentlimit $GLASSFRAGMENTLIMIT" >> /aq2server/action/Docker.cfg
echo "set sv_min_rate $SV_MIN_RATE" >> /aq2server/action/Docker.cfg
echo "set sv_max_rate $SV_MAX_RATE" >> /aq2server/action/Docker.cfg

#  Voting
echo "set use_cvote $USE_CVOTE" >> /aq2server/action/Docker.cfg
echo "set cvote_min $CVOTE_MIN" >> /aq2server/action/Docker.cfg
echo "set cvote_need $CVOTE_NEED" >> /aq2server/action/Docker.cfg
echo "set cvote_pass $CVOTE_PASS" >> /aq2server/action/Docker.cfg
echo "set configlistname $CONFIGLISTNAME" >> /aq2server/action/Docker.cfg
echo "set use_mapvote $USE_MAPVOTE" >> /aq2server/action/Docker.cfg
echo "set mapvote_min $MAPVOTE_MIN" >> /aq2server/action/Docker.cfg
echo "set mapvote_need $MAPVOTE_NEED" >> /aq2server/action/Docker.cfg
echo "set mapvote_pass $MAPVOTE_PASS" >> /aq2server/action/Docker.cfg
echo "set mapvote_waittime $MAPVOTE_WAITTIME" >> /aq2server/action/Docker.cfg
echo "set mv_public $MV_PUBLIC" >> /aq2server/action/Docker.cfg
echo "set use_kickvote $USE_KICKVOTE" >> /aq2server/action/Docker.cfg
echo "set kickvote_min $KICKVOTE_MIN" >> /aq2server/action/Docker.cfg
echo "set kickvote_need $KICKVOTE_NEED" >> /aq2server/action/Docker.cfg
echo "set kickvote_pass $KICKVOTE_PASS" >> /aq2server/action/Docker.cfg
echo "set kickvote_tempban $KICKVOTE_TEMPBAN" >> /aq2server/action/Docker.cfg
echo "set vk_public $VK_PUBLIC" >> /aq2server/action/Docker.cfg
echo "set kv_public $KV_PUBLIC" >> /aq2server/action/Docker.cfg
echo "set mapvote_next $MAPVOTE_NEXT" >> /aq2server/action/Docker.cfg
echo "set mapvote_next_time $MAPVOTE_NEXT_TIME" >> /aq2server/action/Docker.cfg
echo "set use_scramblevote $USE_SCRAMBLEVOTE" >> /aq2server/action/Docker.cfg
echo "set scramblevote_pass $SCRAMBLEVOTE_PASS" >> /aq2server/action/Docker.cfg
echo "set scramblevote_min $SCRAMBLEVOTE_MIN" >> /aq2server/action/Docker.cfg
echo "set scramblevote_need $SCRAMBLEVOTE_NEED" >> /aq2server/action/Docker.cfg

# Flood protection
echo "set flood_msgs $FLOOD_MSGS" >> /aq2server/action/Docker.cfg
echo "set flood_persecond $FLOOD_PERSECOND" >> /aq2server/action/Docker.cfg
echo "set flood_waitdelay $FLOOD_WAITDELAY" >> /aq2server/action/Docker.cfg
echo "set radio_repeat $RADIO_REPEAT" >> /aq2server/action/Docker.cfg
echo "set radio_ban $RADIO_BAN" >> /aq2server/action/Docker.cfg
echo "set radio_time $RADIO_TIME" >> /aq2server/action/Docker.cfg
echo "set radio_max $RADIO_MAX" >> /aq2server/action/Docker.cfg
echo "set sv_crlf $SV_CRLF" >> /aq2server/action/Docker.cfg
echo "set silenceban $SILENCEBAN" >> /aq2server/action/Docker.cfg

# Teamkill parameters
echo "set maxteamkills $MAXTEAMKILLS" >> /aq2server/action/Docker.cfg
echo "set tkbanrounds $TKBANROUNDS" >> /aq2server/action/Docker.cfg
echo "set twbanrounds $TWBANROUNDS" >> /aq2server/action/Docker.cfg
echo "set ff_afterround $FF_AFTERROUND" >> /aq2server/action/Docker.cfg

# Download settings
echo "set sv_downloadserver \"$SV_DOWNLOADSERVER\"" >> /aq2server/action/Docker.cfg
echo "set allow_download $ALLOW_DOWNLOAD" >> /aq2server/action/Docker.cfg
echo "set allow_download_skins $ALLOW_DOWNLOAD_SKINS" >> /aq2server/action/Docker.cfg
echo "set allow_download_players $ALLOW_DOWNLOAD_PLAYERS" >> /aq2server/action/Docker.cfg
echo "set allow_download_pics $ALLOW_DOWNLOAD_PICS" >> /aq2server/action/Docker.cfg
echo "set allow_download_sounds $ALLOW_DOWNLOAD_SOUNDS" >> /aq2server/action/Docker.cfg
echo "set allow_download_others ${ALLOW_DOWNLOAD_OTHERS}" >> /aq2server/action/Docker.cfg
echo "set allow_download_maps ${ALLOW_DOWNLOAD_MAPS}" >> /aq2server/action/Docker.cfg
echo "set allow_download_demos ${ALLOW_DOWNLOAD_DEMOS}" >> /aq2server/action/Docker.cfg

# Video checking
echo "set video_check $VIDEO_CHECK" >> /aq2server/action/Docker.cfg
echo "set video_force_restart $VIDEO_FORCE_RESTART" >> /aq2server/action/Docker.cfg
echo "set video_check_lockpvs $VIDEO_CHECK_LOCKPVS" >> /aq2server/action/Docker.cfg
echo "set video_check_glclear $VIDEO_CHECK_GLCLEAR" >> /aq2server/action/Docker.cfg
echo "set video_check_gldynamic $VIDEO_CHECK_GLDYNAMIC" >> /aq2server/action/Docker.cfg
echo "set video_checktime $VIDEO_CHECKTIME" >> /aq2server/action/Docker.cfg
echo "set video_max_3dfx \"$VIDEO_MAX_3DFX\"" >> /aq2server/action/Docker.cfg
echo "set video_max_3dfxam \"$VIDEO_MAX_3DFXAM\"" >> /aq2server/action/Docker.cfg
echo "set video_max_opengl \"$VIDEO_MAX_OPENGL\"" >> /aq2server/action/Docker.cfg

# General settings
echo "set dmflags $DMFLAGS" >> /aq2server/action/Docker.cfg
echo "set punishkills $PUNISHKILLS" >> /aq2server/action/Docker.cfg
echo "set noscore $NOSCORE" >> /aq2server/action/Docker.cfg
echo "set use_warnings $USE_WARNINGS" >> /aq2server/action/Docker.cfg
echo "set use_rewards $USE_REWARDS" >> /aq2server/action/Docker.cfg
echo "set use_balancer $USE_BALANCER" >> /aq2server/action/Docker.cfg
echo "set use_oldspawns $USE_OLDSPAWNS" >> /aq2server/action/Docker.cfg
echo "set sv_allow_map $SV_ALLOW_MAP" >> /aq2server/action/Docker.cfg
echo "set deadtalk $DEADTALK" >> /aq2server/action/Docker.cfg
echo "set force_skin \"$FORCE_SKIN\"" >> /aq2server/action/Docker.cfg
echo "set ppl_idletime $PPL_IDLETIME" >> /aq2server/action/Docker.cfg
echo "set sv_idleremove $SV_IDLEREMOVE" >> /aq2server/action/Docker.cfg
echo "set sv_idlekick $SV_IDLEKICK" >> /aq2server/action/Docker.cfg
echo "set g_spawn_items $G_SPAWN_ITEMS" >> /aq2server/action/Docker.cfg
echo "set mm_forceteamtalk $MM_FORCETEAMTALK" >> /aq2server/action/Docker.cfg
echo "set mm_adminpwd $MM_ADMINPWD" >> /aq2server/action/Docker.cfg
echo "set mm_allowlock $MM_ALLOWLOCK" >> /aq2server/action/Docker.cfg
echo "set mm_allowcount $MM_ALLOWCOUNT" >> /aq2server/action/Docker.cfg
echo "set mm_pausetime $MM_PAUSETIME" >> /aq2server/action/Docker.cfg
echo "set mm_timeoutcount $MM_TIMEOUTCOUNT" >> /aq2server/action/Docker.cfg
echo "set mm_timeouttime $MM_TIMEOUTTIME" >> /aq2server/action/Docker.cfg
echo "set mm_carryover $MM_CARRYOVER" >> /aq2server/action/Docker.cfg
echo "set use_forfeit $USE_FORFEIT" >> /aq2server/action/Docker.cfg
echo "set forfeit_abandon_time $FORFEIT_ABANDON_TIME" >> /aq2server/action/Docker.cfg
echo "set true_hitbox $TRUE_HITBOX" >> /aq2server/action/Docker.cfg
echo "set use_killcounts $USE_KILLCOUNTS" >> /aq2server/action/Docker.cfg
echo "set use_truedmg $USE_TRUEDMG" >> /aq2server/action/Docker.cfg
echo "set assist_mindmg $ASSIST_MINDMG" >> /aq2server/action/Docker.cfg
echo "set assist_msg $ASSIST_MSG" >> /aq2server/action/Docker.cfg
echo "set hearall $HEARALL" >> /aq2server/action/Docker.cfg
echo "set silentwalk $SILENTWALK" >> /aq2server/action/Docker.cfg
echo "set printrules $PRINTRULES" >> /aq2server/action/Docker.cfg
echo "set timedmsgs $TIMEDMSGS" >> /aq2server/action/Docker.cfg
echo "set g_highscores_dir $G_HIGHSCORES_DIR" >> /aq2server/action/Docker.cfg
echo "set g_highscores_countbots $G_HIGHSCORES_COUNTBOTS" >> /aq2server/action/Docker.cfg

# Misc
echo "set use_buggy_bandolier $USE_BUGGY_BANDOLIER" >> /aq2server/action/Docker.cfg
echo "set medkit_drop $MEDKIT_DROP" >> /aq2server/action/Docker.cfg
echo "set medkit_time $MEDKIT_TIME" >> /aq2server/action/Docker.cfg
echo "set medkit_instant $MEDKIT_INSTANT" >> /aq2server/action/Docker.cfg
echo "set respawn_effect $RESPAWN_EFFECT" >> /aq2server/action/Docker.cfg
echo "set item_respawnmode $ITEM_RESPAWNMODE" >> /aq2server/action/Docker.cfg
echo "set item_respawn $ITEM_RESPAWN" >> /aq2server/action/Docker.cfg
echo "set ammo_respawn $AMMO_RESPAWN" >> /aq2server/action/Docker.cfg
echo "set weapon_respawn $WEAPON_RESPAWN" >> /aq2server/action/Docker.cfg
echo "set wave_time $WAVE_TIME" >> /aq2server/action/Docker.cfg
echo "set zoom_comp $ZOOM_COMP" >> /aq2server/action/Docker.cfg
echo "set item_kit_mode $ITEM_KIT_MODE" >> /aq2server/action/Docker.cfg
echo "set sv_redirect_address \"$SV_REDIRECT_ADDRESS\"" >> /aq2server/action/Docker.cfg
echo "set sv_load_ent $SV_LOAD_ENT" >> /aq2server/action/Docker.cfg
echo "set sv_status_ext $SV_STATUS_EXT" >> /aq2server/action/Docker.cfg
echo "set use_buggy_ent_hitbox $USE_BUGGY_ENT_HITBOX" >> /aq2server/action/Docker.cfg


# Game mode settings
echo "set deathmatch $DEATHMATCH" >> /aq2server/action/Docker.cfg
echo "set teamplay $TEAMPLAY" >> /aq2server/action/Docker.cfg
echo "set teamdm $TEAMDM" >> /aq2server/action/Docker.cfg
echo "set teamdm_respawn $TEAMDM_RESPAWN" >> /aq2server/action/Docker.cfg
echo "set ctf $CTF" >> /aq2server/action/Docker.cfg
echo "set ctf_mode $CTF_MODE" >> /aq2server/action/Docker.cfg
echo "set ctf_rewards $CTF_REWARDS" >> /aq2server/action/Docker.cfg
echo "set ctf_forcejoin \"$CTF_FORCEJOIN\"" >> /aq2server/action/Docker.cfg
echo "set ctf_dropflag $CTF_DROPFLAG" >> /aq2server/action/Docker.cfg
echo "set ctf_respawn $CTF_RESPAWN" >> /aq2server/action/Docker.cfg
echo "set ctf_model $CTF_MODEL" >> /aq2server/action/Docker.cfg
echo "set capturelimit $CAPTURELIMIT" >> /aq2server/action/Docker.cfg
echo "set ctf_dyn_respawn $CTF_DYN_RESPAWN" >> /aq2server/action/Docker.cfg

echo "set use_3teams $USE_3TEAMS" >> /aq2server/action/Docker.cfg
echo "set use_tourney $USE_TOURNEY" >> /aq2server/action/Docker.cfg
echo "set tourney_lca $TOURNEY_LCA" >> /aq2server/action/Docker.cfg
echo "set matchmode $MATCHMODE" >> /aq2server/action/Docker.cfg
echo "set darkmatch $DARKMATCH" >> /aq2server/action/Docker.cfg
echo "set day_cycle $DAY_CYCLE" >> /aq2server/action/Docker.cfg
echo "set auto_menu $AUTO_MENU" >> /aq2server/action/Docker.cfg
echo "set auto_join $AUTO_JOIN" >> /aq2server/action/Docker.cfg
echo "set auto_equip $AUTO_EQUIP" >> /aq2server/action/Docker.cfg
echo "set mm_captain_teamname $MM_CAPTAIN_TEAMNAME" >> /aq2server/action/Docker.cfg

echo "set highlander $HIGHLANDER" >> /aq2server/action/Docker.cfg

echo "set jump $JUMP" >> /aq2server/action/Docker.cfg

# LTK (bot) settings
echo "set ltk_loadbots $LTK_LOADBOTS" >> /aq2server/action/Docker.cfg
echo "set ltk_botfile $LTK_BOTFILE" >> /aq2server/action/Docker.cfg
echo "set ltk_skill $LTK_SKILL" >> /aq2server/action/Docker.cfg
echo "set ltk_chat $LTK_CHAT" >> /aq2server/action/Docker.cfg
echo "set ltk_jumpy $LTK_JUMPY" >> /aq2server/action/Docker.cfg
echo "set ltk_routing $LTK_ROUTING" >> /aq2server/action/Docker.cfg
echo "set ltk_classic $LTK_CLASSIC" >> /aq2server/action/Docker.cfg
echo "set am $AM" >> /aq2server/action/Docker.cfg
echo "set am_botcount $AM_BOTCOUNT" >> /aq2server/action/Docker.cfg
echo "set am_team $AM_TEAM" >> /aq2server/action/Docker.cfg
echo "set am_newnames $AM_NEWNAMES" >> /aq2server/action/Docker.cfg

# Rektek bot settings
echo "set bot_enable $BOT_ENABLE" >> /aq2server/action/Docker.cfg
echo "set bot_playercount $BOT_PLAYERCOUNT" >> /aq2server/action/Docker.cfg
echo "set bot_skill $BOT_SKILL" >> /aq2server/action/Docker.cfg
echo "set bot_skill_threshold $BOT_SKILL_THRESHOLD" >> /aq2server/action/Docker.cfg
echo "set bot_remember $BOT_REMEMBER" >> /aq2server/action/Docker.cfg
echo "set bot_reaction $BOT_REACTION" >> /aq2server/action/Docker.cfg
echo "set bot_maxteam $BOT_MAXTEAM" >> /aq2server/action/Docker.cfg
echo "set bot_rush $BOT_RUSH" >> /aq2server/action/Docker.cfg
echo "set bot_randvoice $BOT_RANDVOICE" >> /aq2server/action/Docker.cfg
echo "set bot_randskill $BOT_RANDSKILL" >> /aq2server/action/Docker.cfg
echo "set bot_randname $BOT_RANDNAME" >> /aq2server/action/Docker.cfg
echo "set bot_chat $BOT_CHAT" >> /aq2server/action/Docker.cfg
echo "set bot_personality $BOT_PERSONALITY" >> /aq2server/action/Docker.cfg
echo "set bot_ragequit $BOT_RAGEQUIT" >> /aq2server/action/Docker.cfg
echo "set bot_countashuman $BOT_COUNTASHUMAN" >> /aq2server/action/Docker.cfg
echo "set bot_navautogen $BOT_NAVAUTOGEN" >> /aq2server/action/Docker.cfg
echo "set bot_debug $BOT_DEBUG" >> /aq2server/action/Docker.cfg
echo "set bot_reportasclient $BOT_REPORTASCLIENT" >> /aq2server/action/Docker.cfg

# Limits
echo "set fraglimit $FRAGLIMIT" >> /aq2server/action/Docker.cfg
echo "set timelimit $TIMELIMIT" >> /aq2server/action/Docker.cfg
echo "set roundlimit $ROUNDLIMIT" >> /aq2server/action/Docker.cfg
echo "set roundtimelimit $ROUNDTIMELIMIT" >> /aq2server/action/Docker.cfg
echo "set limchasecam $LIMCHASECAM" >> /aq2server/action/Docker.cfg
echo "set knifelimit $KNIFELIMIT" >> /aq2server/action/Docker.cfg
echo "set sv_iplimit $IPLIMIT" >> /aq2server/action/Docker.cfg

# Weapons and items
echo "set allweapon $ALLWEAPON" >> /aq2server/action/Docker.cfg
echo "set weapons $WEAPONS" >> /aq2server/action/Docker.cfg
echo "set wp_flags $WP_FLAGS" >> /aq2server/action/Docker.cfg
echo "set allitem $ALLITEM" >> /aq2server/action/Docker.cfg
echo "set items $ITEMS" >> /aq2server/action/Docker.cfg
echo "set itm_flags $ITM_FLAGS" >> /aq2server/action/Docker.cfg
echo "set ir $IR" >> /aq2server/action/Docker.cfg
echo "set tgren $TGREN" >> /aq2server/action/Docker.cfg
echo "set dmweapon $DMWEAPON" >> /aq2server/action/Docker.cfg
echo "set hc_single $HC_SINGLE" >> /aq2server/action/Docker.cfg
echo "set use_classic $USE_CLASSIC" >> /aq2server/action/Docker.cfg
echo "set dm_choose $DM_CHOOSE" >> /aq2server/action/Docker.cfg
echo "set dm_shield $DM_SHIELD" >> /aq2server/action/Docker.cfg
echo "set uvtime $UVTIME" >> /aq2server/action/Docker.cfg
echo "set allow_hoarding $ALLOW_HOARDING" >> /aq2server/action/Docker.cfg
echo "set medkit_drop $MEDKIT_DROP" >> /aq2server/action/Docker.cfg
echo "set medkit_time $MEDKIT_TIME" >> /aq2server/action/Docker.cfg
echo "set use_randoms $USE_RANDOMS" >> /aq2server/action/Docker.cfg
echo "set unique_weapons $UNIQUE_WEAPONS" >> /aq2server/action/Docker.cfg
echo "set unique_items $UNIQUE_ITEMS" >> /aq2server/action/Docker.cfg
echo "set gun_dualmk23_enhance $GUN_DUALMK23_ENHANCE" >> /aq2server/action/Docker.cfg
echo "set loud_guns $LOUD_GUNS" >> /aq2server/action/Docker.cfg
echo "set sync_guns $SYNC_GUNS" >> /aq2server/action/Docker.cfg
echo "set use_gren_bonk $USE_GREN_BONK" >> /aq2server/action/Docker.cfg
echo "set lca_grenade $LCA_GRENADE" >> /aq2server/action/Docker.cfg

# Q2proded
echo "set g_protocol_extensions $G_PROTOCOL_EXTENSIONS" >> /aq2server/action/Docker.cfg
echo "set sv_uptime $SV_UPTIME" >> /aq2server/action/Docker.cfg
echo "set sv_calcpings_method $SV_CALCPINGS_METHOD" >> /aq2server/action/Docker.cfg
echo "set sv_waterjump_hack $SV_WATERJUMP_HACK" >> /aq2server/action/Docker.cfg
echo "set sv_packetdup_hack $SV_PACKETDUP_HACK" >> /aq2server/action/Docker.cfg
echo "set net_maxmsglen $NET_MAXMSGLEN" >> /aq2server/action/Docker.cfg
echo "set logfile_flush $LOGFILE_FLUSH" >> /aq2server/action/Docker.cfg
echo "set logfile_name $LOGFILE_NAME" >> /aq2server/action/Docker.cfg
echo "set logfile_prefix \"$LOGFILE_PREFIX\"" >> /aq2server/action/Docker.cfg
echo "set logfile $LOGFILE" >> /aq2server/action/Docker.cfg
echo "set stat_logs $STAT_LOGS" >> /aq2server/action/Docker.cfg
echo "addstuffcmd begin \"$ADDSTUFFCMD_BEGIN\"" >> /aq2server/action/Docker.cfg

# MVD
echo "set use_mvd2 $USE_MVD2" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_enable $SV_MVD_ENABLE" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_maxclients $SV_MVD_MAXCLIENTS" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_begincmd \"putaway; h_cycle\"" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_scorecmd \"h_cycle\"" >> /aq2server/action/Docker.cfg
echo "alias h_cycle \"h_cycle_sb; h_cycle_sb; h_cycle_sb; h_cycle_sb; h_cycle_sb\"" >> /aq2server/action/Docker.cfg
echo "alias h_cycle_sb \"wait; help; wait 40; help; wait 40; putaway;\"" >> /aq2server/action/Docker.cfg
echo "set mvd_default_map $MVD_DEFAULT_MAP" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_maxtime $SV_MVD_MAXTIME" >> /aq2server/action/Docker.cfg
echo "set mvd_snaps $MVD_SNAPS" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_nomsgs $SV_MVD_NOMSGS" >> /aq2server/action/Docker.cfg
echo "set sv_mvd_nogun $SV_MVD_NOGUN" >> /aq2server/action/Docker.cfg
echo 'alias mvdrec "say MVD recording started: ${com_date}_${com_time}_${mapname}.mvd2; mvdrecord -z ${com_date}_${com_time}_${mapname}"' >> /aq2server/action/Docker.cfg

# Stats feed (in MVD demos)
echo "set stats_feed $STATS_FEED" >> /aq2server/action/Docker.cfg
echo "set stats_live_ms $STATS_LIVE_MS" >> /aq2server/action/Docker.cfg

# Aimlog
echo "set sv_aimlog $SV_AIMLOG" >> /aq2server/action/Docker.cfg
echo "set sv_aimlog_dir \"$SV_AIMLOG_DIR\"" >> /aq2server/action/Docker.cfg

# Antilag
echo "set sv_antilag $SV_ANTILAG" >> /aq2server/action/Docker.cfg
echo "set sv_antilag_interp $SV_ANTILAG_INTERP" >> /aq2server/action/Docker.cfg
echo "set sv_limp_highping $SV_LIMP_HIGHPING" >> /aq2server/action/Docker.cfg

# Protocol 38
echo "set use_indicators $USE_INDICATORS" >> /aq2server/action/Docker.cfg
echo "set use_xerp $USE_XERP" >> /aq2server/action/Docker.cfg
echo "set spectator_hud $SPECTATOR_HUD" >> /aq2server/action/Docker.cfg
echo "set new_irvision $NEW_IRVISION" >> /aq2server/action/Docker.cfg

# Set ini files
echo "set ininame teamplay.ini" >> /aq2server/action/Docker.cfg
echo "set maplistname maplist.ini" >> /aq2server/action/Docker.cfg

# Display serverinfo in console when server starts up
echo "hostname" >> /aq2server/action/Docker.cfg
echo "serverinfo" >> /aq2server/action/Docker.cfg

# Espionage settings
echo "set esp $ESP" >> /aq2server/action/Docker.cfg
echo "set esp_enhancedslippers $ESP_ENHANCEDSLIPPERS" >> /aq2server/action/Docker.cfg
echo "set esp_punish $ESP_PUNISH" >> /aq2server/action/Docker.cfg
echo "set esp_leaderequip $ESP_LEADEREQUIP" >> /aq2server/action/Docker.cfg
echo "set esp_leaderenhance $ESP_LEADERENHANCE" >> /aq2server/action/Docker.cfg
echo "set esp_matchmode $ESP_MATCHMODE" >> /aq2server/action/Docker.cfg
echo "set esp_respawn_uvtime $ESP_RESPAWN_UVTIME" >> /aq2server/action/Docker.cfg
echo "set esp_atl $ESP_ATL" >> /aq2server/action/Docker.cfg
echo "set esp_etv_halftime $ESP_ETV_HALFTIME" >> /aq2server/action/Docker.cfg
echo "set esp_debug $ESP_DEBUG" >> /aq2server/action/Docker.cfg
echo "set medkit_max $MEDKIT_MAX" >> /aq2server/action/Docker.cfg
echo "set medkit_value $MEDKIT_VALUE" >> /aq2server/action/Docker.cfg


## Set logfile_prefix if stat_logs is enabled (official servers only)
if [ "${STAT_LOGS}" == "1" ]; then
  echo 'set logfile_prefix "[%Y-%m-%d %H:%M] "' >> /aq2server/action/Docker.cfg
fi
# stat_log apikey
echo "set stat_apikey \"$STAT_APIKEY\"" >> /aq2server/action/Docker.cfg

## Server/Discord announcement info
echo "set sv_curl_enable $SV_CURL_ENABLE" >> /aq2server/action/Docker.cfg
echo "set sv_curl_stat_enable $SV_CURL_STAT_ENABLE" >> /aq2server/action/Docker.cfg
echo "set sv_discord_announce_enable $SV_DISCORD_ANNOUNCE_ENABLE" >> /aq2server/action/Docker.cfg
echo "set sv_aws_access_key $SV_AWS_ACCESS_KEY" >> /aq2server/action/Docker.cfg
echo "set sv_aws_secret_key $SV_AWS_SECRET_KEY" >> /aq2server/action/Docker.cfg
echo "set sv_curl_discord_info_url $SV_CURL_DISCORD_INFO_URL" >> /aq2server/action/Docker.cfg
echo "set sv_curl_discord_pickup_url $SV_CURL_DISCORD_PICKUP_URL" >> /aq2server/action/Docker.cfg
echo "set sv_curl_stat_api_url $SV_CURL_STAT_API_URL" >> /aq2server/action/Docker.cfg
echo "set msgflags $MSGFLAGS" >> /aq2server/action/Docker.cfg
echo "set use_pickup $USE_PICKUP" >> /aq2server/action/Docker.cfg

# Load map
echo "map $default_map" >> /aq2server/action/Docker.cfg

# Setup S3 vars to allow for demo uploading
sed -i "s-AWS_ACCESS_KEY-$AWS_ACCESS_KEY-g" /home/admin/.s3cfg
sed -i "s-AWS_SECRET_KEY-$AWS_SECRET_KEY-g" /home/admin/.s3cfg

# TNG IRC Bot
echo "set ircserver $IRC_SERVER" >> /aq2server/action/Docker.cfg
echo "set ircchannel $IRC_CHANNEL" >> /aq2server/action/Docker.cfg
echo "set ircuser $server_id" >> /aq2server/action/Docker.cfg
echo "set ircbot $IRC_BOT" >> /aq2server/action/Docker.cfg

# Start the server!
exec /aq2server/q2proded +set game action +set net_port $PORT +exec Docker.cfg +seta server_id $server_id +seta server_ip $server_ip
