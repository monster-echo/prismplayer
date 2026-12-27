import { SubtitleAnchor, SubtitleCalibration } from '../main/ets/common/SubtitleCalibration';
import { CastProgress } from '../main/ets/common/CastProgress';
import { CloudDrive } from '../main/ets/common/CloudDrive';
import { PlaybackTelemetry } from '../main/ets/common/PlaybackTelemetry';
import { SubtitleRouting } from '../main/ets/common/SubtitleRouting';
import { Formatters } from '../main/ets/common/Formatters';
import { SubtitleEngine } from '../main/ets/services/SubtitleEngine';
import { FilmSummary, WikiSummary } from '../main/ets/common/FilmSummary';
import { LibraryScan } from '../main/ets/common/LibraryScan';
import { MediaItem, PlayerTrackItem, RemoteFileEntry, TmdbCandidate } from '../main/ets/common/Types';
import { SoftSeekGate } from '../main/ets/common/SoftSeekGate';
import { SoftTextTimeline, SoftTrackCatalog } from '../main/ets/common/SoftTrackCatalog';
import { describe, it, expect } from '@ohos/hypium';
import {
  AbLoopController,
  clampAudioDelayMs,
  clampVideoZoom,
  clampVolumeGainPct,
  computeAlignedPictureRect,
  computeEffectivePlayerVolume,
  computeRotationFitScale,
  formatAudioDelayLabel,
  formatSleepTimerRemain,
  isPointInMaskZone,
  nextVideoRotation,
  resolveLongPressAction,
  SleepTimerController,
  subtitleClearance
} from '../main/ets/common/PlayerControls';
import { PictureRect } from '../main/ets/common/VideoLayout';

function testFilm(id: string, source: string): MediaItem {
  return {
    id, sourceId: source, sourceType: 'webdav', remotePath: id, streamUrl: id, fileName: id, fileSize: 0,
    mediaType: 'movie', seriesKey: '', seriesTitle: '', seasonNo: 0, episodeNo: 0,
    title: 'Test', originalTitle: '', year: 2014, overview: '', posterUrl: '', backdropUrl: '', rating: 0,
    qualityTag: '', tmdbId: 0, durationMs: 10143940, subtitleUrl: '', addedAt: 0
  };
}

function sidecarRows(names: string[]): RemoteFileEntry[] {
  const rows: RemoteFileEntry[] = [];
  for (const name of names) {
    rows.push({ name, path: name, fullUrl: '/' + name, size: 100, lastModified: '', contentType: '',
      isDirectory: false, isVideo: Formatters.isVideoFile(name), isSubtitle: Formatters.isSubtitleFile(name) });
  }
  Formatters.pairVobSub(rows);
  return rows;
}

export default function playerControlsTest() {
  describe('PlayerControlsUnitTests', () => {
    it('scan_filters_extras_but_not_similar_titles_or_unknown_lengths', 0, () => {
      const rows = sidecarRows(['Movie.Sample.mkv', 'sample-Interstellar (2014) 1080p.mkv', 'Sky-trailer.mp4',
        'Trailer Park Boys.S01E01.mkv', 'The Sample Story.2022.mkv', 'Sky.mp4']);
      expect(rows.slice(0, 3).every(row => LibraryScan.skipFile(row))).assertTrue();
      expect(rows.slice(3).some(row => LibraryScan.skipFile(row))).assertFalse();
      rows[5].size = 0;
      expect(LibraryScan.skipFile(rows[5])).assertFalse();
      rows[5].sizeKnown = true;
      expect(LibraryScan.skipFile(rows[5])).assertTrue();
      expect(LibraryScan.skipDirectory('Extras')).assertTrue();
      expect(LibraryScan.skipDirectory('Extraordinary')).assertFalse();
    });

    it('scan_keeps_access_to_explicit_and_favorite_extras', 0, () => {
      const item = testFilm('Sky.Sample.mkv', 'nas');
      expect(LibraryScan.legacyExtra(item)).assertTrue();
      item.isFavorite = true;
      expect(LibraryScan.legacyExtra(item)).assertFalse();
      item.isFavorite = false;
      item.scanStamp = 'explicit';
      expect(LibraryScan.legacyExtra(item)).assertFalse();
      expect(LibraryScan.query(item)).assertEqual('');
    });

    it('film_summary_rejects_unrelated_and_ambiguous_pages', 0, () => {
      const page: WikiSummary = {
        type: 'standard', title: '天空 (电影)', description: '科幻电影', extract: '《天空》是2014年上映的作品。',
        thumbnail: { source: 'https://upload.wikimedia.org/wikipedia/zh/1/12/Sky.jpg' }
      };
      expect(FilmSummary.candidate(page, '天空')?.year).assertEqual(2014);
      expect(FilmSummary.candidate(page, '天空')?.title).assertEqual('天空');
      page.description = '2014年电影导演';
      expect(FilmSummary.candidate(page, '天空') === null).assertTrue();
      page.description = '2014年小说';
      expect(FilmSummary.candidate(page, '天空') === null).assertTrue();
      page.type = 'disambiguation';
      page.description = '2014年电影';
      expect(FilmSummary.candidate(page, '天空') === null).assertTrue();
    });

    it('scan_invalidates_index_when_sidecars_change_or_disappear', 0, () => {
      const rows = sidecarRows(['Test.mp4', 'Test.srt', 'poster.jpg']);
      const stamp = LibraryScan.sidecarStamp(rows);
      expect(LibraryScan.sidecarStamp(rows.slice().reverse())).assertEqual(stamp);
      rows[1].lastModified = 'tomorrow';
      expect(LibraryScan.sidecarStamp(rows) === stamp).assertFalse();
      rows[1].lastModified = '';
      expect(LibraryScan.sidecarStamp(rows.slice(0, 2)) === stamp).assertFalse();
    });

    it('scan_keeps_favorite_manual_match_and_added_time_with_new_subtitle', 0, () => {
      const previous = testFilm('A', 'nas');
      previous.isFavorite = true;
      previous.manualMetadata = true;
      previous.title = '改正的标题';
      previous.addedAt = 100;
      previous.posterUrl = 'old.jpg';
      const fresh = testFilm('A', 'nas');
      fresh.durationMs = 0;
      fresh.posterUrl = 'new.jpg';
      fresh.subtitleUrl = 'new.srt';
      LibraryScan.retain(fresh, previous);
      expect(fresh.durationMs).assertEqual(previous.durationMs);
      expect(fresh.title).assertEqual(previous.title);
      expect(fresh.isFavorite).assertTrue();
      expect(fresh.addedAt).assertEqual(100);
      expect(fresh.posterUrl).assertEqual(previous.posterUrl);
      expect(fresh.subtitleUrl).assertEqual('new.srt');
    });

    it('poster_requires_an_unambiguous_equal_title_and_year', 0, () => {
      const item = testFilm('A', 'nas');
      const right: TmdbCandidate = { kind: 'movie', title: '测试', originalTitle: 'Test', year: 2014, tmdbId: 1,
        overview: '', rating: 0, posterUrl: 'movie.jpg', backdropUrl: '' };
      const wrong: TmdbCandidate = { kind: 'movie', title: 'Test', originalTitle: '', year: 2001, tmdbId: 2,
        overview: '', rating: 0, posterUrl: 'wrong.jpg', backdropUrl: '' };
      expect(LibraryScan.match(item, [wrong, right])?.tmdbId).assertEqual(1);
      expect(LibraryScan.match(item, [wrong]) === null).assertTrue();
      wrong.year = 2014;
      expect(LibraryScan.match(item, [wrong, right]) === null).assertTrue();
      item.title = 'other';
      expect(LibraryScan.match(item, [right]) === null).assertTrue();
    });

    it('poster_excludes_local_private_looking_names_and_user_choices', 0, () => {
      const item = testFilm('A', 'nas');
      item.sourceType = 'local';
      expect(LibraryScan.query(item)).assertEqual('');
      item.sourceType = 'webdav';
      item.title = 'IMG_20240202';
      expect(LibraryScan.query(item)).assertEqual('');
      item.title = 'Sky';
      item.manualMetadata = true;
      expect(LibraryScan.query(item)).assertEqual('');
      item.manualMetadata = false;
      item.year = 0;
      expect(LibraryScan.query(item)).assertEqual('');
      item.mediaType = 'episode';
      item.episodeNo = 5;
      item.seriesTitle = 'Sky';
      expect(LibraryScan.query(item)).assertEqual('Sky');
    });

    it('cast_waits_for_receiver_playback_before_adopting_timeline', 0, () => {
      const clock = new CastProgress();
      const id = clock.begin(28000, 66000);
      expect(clock.update(id, false, 0)).assertFalse();
      expect(clock.position).assertEqual(28000);
      expect(clock.update(id, true, 29600)).assertTrue();
      expect(clock.position).assertEqual(29600);
      expect(clock.update(id, false, 30000)).assertTrue();
      expect(clock.playing).assertFalse();
      expect(clock.confirmed).assertTrue();
    });

    it('cast_discards_late_events_and_clamps_receiver_seek', 0, () => {
      const clock = new CastProgress();
      const id = clock.begin(8000, 27000);
      clock.end();
      expect(clock.update(id, true, 10000)).assertFalse();
      const next = clock.begin(0, 27000);
      expect(clock.update(id, true, 10000)).assertFalse();
      expect(clock.position).assertEqual(0);
      expect(clock.update(next, true, 38000)).assertTrue();
      expect(clock.position).assertEqual(27000);
      expect(clock.clamp(-20)).assertEqual(0);
      expect(clock.update(next, undefined, -1)).assertTrue();
      expect(clock.position).assertEqual(27000);
    });

    it('cast_keeps_long_movie_positions_when_duration_is_not_ready', 0, () => {
      const clock = new CastProgress();
      const id = clock.begin(8532560, 0);
      expect(clock.update(id, true)).assertTrue();
      expect(clock.position).assertEqual(8532560);
      expect(clock.update(id, undefined, 8700040)).assertTrue();
      expect(clock.position).assertEqual(8700040);
    });

    it('cloud_uses_only_fixed_https_origins_for_official_presets', 0, () => {
      expect(CloudDrive.validate(CloudDrive.PAN, CloudDrive.endpoint(CloudDrive.NUT), 'test', 'dummy').length > 0).assertTrue();
      expect(CloudDrive.validate(CloudDrive.PAN, CloudDrive.endpoint(CloudDrive.PAN), 'test', 'dummy')).assertEqual('');
      expect(CloudDrive.validate(CloudDrive.NUT, CloudDrive.endpoint(CloudDrive.NUT), '', '').length > 0).assertTrue();
      expect(CloudDrive.validate(CloudDrive.DAV, 'https://user@example.org/dav', '', '').length > 0).assertTrue();
    });

    it('openlist_appends_dav_only_for_bare_hosts_and_keeps_custom_paths', 0, () => {
      expect(CloudDrive.address(CloudDrive.MOUNT, ' http://127.0.0.1:5244/ ')).assertEqual('http://127.0.0.1:5244/dav');
      expect(CloudDrive.address(CloudDrive.MOUNT, 'https://list.example.com/files/dav/')).assertEqual('https://list.example.com/files/dav');
      expect(CloudDrive.address(CloudDrive.DAV, 'https://dav.example.com')).assertEqual('https://dav.example.com');
    });

    it('webdav_rejects_a_200_login_page_or_truncated_xml', 0, () => {
      expect(CloudDrive.multistatus('<html><body>Sign in</body></html>')).assertFalse();
      expect(CloudDrive.multistatus('<D:multistatus><D:response><D:href>/dav/</D:href>')).assertFalse();
      expect(CloudDrive.multistatus('<D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/</D:href></D:response></D:multistatus>')).assertTrue();
      expect(CloudDrive.multistatus('<multistatus><response><href>/</href></response></multistatus>')).assertTrue();
    });

    it('recognizes_only_supported_subtitle_directories', 0, () => {
      expect(Formatters.subtitleFolder('SuBs')).assertTrue();
      expect(Formatters.subtitleFolder('字幕')).assertTrue();
      expect(Formatters.subtitleFolder('Subtitles')).assertTrue();
      expect(Formatters.subtitleFolder('Subway')).assertFalse();
      expect(Formatters.isSubtitleFile('Track.smi')).assertTrue();
    });

    it('selects_simplified_without_attaching_generic_subs_to_samples_or_second_films', 0, () => {
      const rows = sidecarRows(['Sky.mp4', 'Sky.Sample.mp4', 'English.srt', 'Chinese Traditional.chi.srt',
        'Chinese Simplified.chi.srt', 'OtherMovie.srt']);
      const options = Formatters.matchSidecarSubtitles(rows, 'Sky.mp4');
      expect(options.length).assertEqual(3);
      expect(options[0].url).assertEqual('/Chinese Simplified.chi.srt');
      expect(options[1].label).assertEqual('繁体中文');
      expect(Formatters.matchSidecarSubtitles(rows, 'Sky.Sample.mp4').length).assertEqual(0);
      const many = sidecarRows(['Sky.mp4', 'River.mp4', 'English.srt']);
      expect(Formatters.matchSidecarSubtitles(many, 'Sky.mp4').length).assertEqual(0);
    });

    it('resolves_vobsub_pairs_without_advertising_orphans', 0, () => {
      const rows = sidecarRows(['Orbit.mkv', 'Orbit.Chinese.IDX', 'Orbit.Chinese.sub', 'Orbit.en.idx', 'Other.sub']);
      const options = Formatters.matchSidecarSubtitles(rows, 'Orbit.mkv');
      expect(options.length).assertEqual(1);
      expect(options[0].pairedUrl).assertEqual('/Orbit.Chinese.sub');
      expect(options[0].lang).assertEqual('zh');
    });

    it('handles_trailing_separators_and_avoids_other_series', 0, () => {
      const rows = sidecarRows(['Blue_.mp4', 'Blue_eng.srt', 'Blue2.zh.srt', 'River.S01E02.chs.srt', 'Lake.S01E02.srt']);
      expect(Formatters.matchSidecarSubtitles(rows, 'Blue_.mp4').length).assertEqual(1);
      expect(Formatters.matchSidecarSubtitles(rows, 'River S01E02 1080p.mp4').length).assertEqual(1);
    });

    it('maps_linear_drift_with_fixed_offset_without_changing_original_cues', 0, () => {
      const curve = SubtitleCalibration.fit({original: 24000, video: 26200}, {original: 2424000, video: 2526200});
      expect(curve !== null).assertTrue();
      if (!curve) return;
      const track = SubtitleEngine.parse('1\n00:20:24,000 --> 00:20:26,400\nTest\n', 'x', 'x.srt');
      const aligned = SubtitleCalibration.apply(track.cues, curve);
      expect(aligned[0].startMs).assertEqual(1276200);
      expect(aligned[0].endMs).assertEqual(1278700);
      expect(track.cues[0].startMs).assertEqual(1224000);
      expect(SubtitleEngine.findActiveCues(aligned, 1276201, 300).length).assertEqual(0);
      expect(SubtitleEngine.findActiveCues(aligned, 1276501, 300).length).assertEqual(1);
    });

    it('refuses_short_reversed_or_different_cut_anchors', 0, () => {
      const a: SubtitleAnchor = { original: 12000, video: 13000 };
      expect(SubtitleCalibration.fit(a, {original: 16000, video: 17000}) === null).assertTrue();
      expect(SubtitleCalibration.fit(a, {original: 99000, video: 1000}) === null).assertTrue();
      expect(SubtitleCalibration.fit(a, {original: 99000, video: 135000}) === null).assertTrue();
    });

    it('matches_language_tagged_sup_without_attaching_another_movie', 0, () => {
      const entries: RemoteFileEntry[] = [];
      for (const name of ['Orbit.zh.SUP', 'Elsewhere.sup', 'Orbit.en.srt', 'OrbitX.sup']) {
        entries.push({ name, path: name, fullUrl: '/' + name, size: 512, lastModified: '', contentType: '',
          isDirectory: false, isVideo: false, isSubtitle: Formatters.isSubtitleFile(name) });
      }
      const list = Formatters.matchSidecarSubtitles(entries, 'Orbit.mkv');
      expect(list.length).assertEqual(2);
      expect(list[0].format).assertEqual('sup');
      expect(list[1].format).assertEqual('srt');
    });

    it('maps_all_32_pgs_rows_without_renumbering_native_audio', 0, () => {
      const rows: PlayerTrackItem[] = [];
      for (let i = 14; i <= 45; i++) {
        rows.push({ index: i, kind: 'subtitle', label: 'same', language: 'und', codec: 'hdmv_pgs_subtitle', details: '' });
      }
      const audio: PlayerTrackItem = { index: 7, kind: 'audio', label: 'audio', language: 'eng', codec: 'aac', details: '' };
      const merged = SubtitleRouting.merge([audio, rows[0]], rows, false);
      expect(merged.length).assertEqual(33);
      expect(merged[0].index).assertEqual(7);
      expect(SubtitleRouting.stream(merged[32].index)).assertEqual(45);
      expect(SubtitleRouting.bitmap(merged[32].codec)).assertTrue();
      expect(SubtitleRouting.bitmap('subrip')).assertFalse();
    });

    it('routes_missing_and_unified_text_tracks_by_container_index', 0, () => {
      const track: PlayerTrackItem = { index: 8, kind: 'subtitle', label: 'T', language: 'eng', codec: 'subrip', details: '' };
      expect(SubtitleRouting.merge([track], [track], false)[0].index).assertEqual(8);
      expect(SubtitleRouting.merge([], [track], false)[0].index).assertEqual(SubtitleRouting.containerBase + 8);
      expect(SubtitleRouting.merge([track], [track], true)[0].index).assertEqual(SubtitleRouting.containerBase + 8);
    });

    it('keeps_time_before_zero_blank_and_supports_advance', 0, () => {
      expect(SubtitleRouting.time(110, 500)).assertEqual(-390);
      expect(SubtitleRouting.time(2300, -500)).assertEqual(2800);
      expect(SubtitleRouting.time(2300, 500)).assertEqual(1800);
    });

    it('keeps_text_sidecars_and_timing_intact', 0, () => {
      const srt = SubtitleEngine.parse('1\n00:00:01,000 --> 00:00:03,000\nFirst\n', 'a.srt', 'a.srt');
      const vtt = SubtitleEngine.parse('WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nSecond\n', 'b.vtt', 'b.vtt');
      const ass = SubtitleEngine.parse('[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Third\n', 'c.ass', 'c.ass');
      for (const track of [srt, vtt, ass]) {
        expect(track.cues.length).assertEqual(1);
        expect(SubtitleEngine.findActiveCues(track.cues, 1200, 500).length).assertEqual(0);
        expect(SubtitleEngine.findActiveCues(track.cues, 1700, 500).length).assertEqual(1);
      }
    });

    it('preserves_queued_video_when_proxy_reaches_eof', 0, () => {
      expect(PlaybackTelemetry.queueEndMs(114000, 180000, 60800)).assertEqual(174800);
      expect(PlaybackTelemetry.queueEndMs(145000, 180000, 40000)).assertEqual(180000);
      expect(PlaybackTelemetry.queueEndMs(145000, 180000, Number.NaN)).assertEqual(0);
      expect(PlaybackTelemetry.queueEndMs(145000, 180000, -1)).assertEqual(0);
    });
    it('separates_source_decode_output_and_compressed_queue', 0, () => {
      expect(PlaybackTelemetry.frames(24000 / 1001, 23.5, 21.6)).assertEqual('片源 23.98 · 解码 23.5 · 输出 21.6 fps');
      expect(PlaybackTelemetry.queue(2240, 0.013)).assertEqual('视频队列 2.2 s · 丢帧率 1.3%');
      expect(PlaybackTelemetry.frames(0, Number.NaN, -1)).assertEqual('解码 — · 输出 — fps');
      expect(PlaybackTelemetry.queue(-1, Number.NaN)).assertEqual('视频队列 — s · 丢帧率 —');
    });

    it('offers_a_same_source_cut_only_when_timestamps_are_compatible', 0, () => {
      const movie = testFilm('4K', 'nas');
      const alternate = testFilm('1080p', 'nas');
      expect(PlaybackTelemetry.compatibleEdition(movie, alternate, 10144220)).assertTrue();
      expect(PlaybackTelemetry.compatibleEdition(movie, movie, 10144220)).assertFalse();
      expect(PlaybackTelemetry.compatibleEdition(movie, alternate, 10155000)).assertFalse();
      expect(PlaybackTelemetry.compatibleEdition(movie, testFilm('other', 'private'), 10144220)).assertFalse();
      alternate.year = 2019;
      expect(PlaybackTelemetry.compatibleEdition(movie, alternate, 10144220)).assertFalse();
      movie.tmdbId = 1;
      alternate.tmdbId = 2;
      expect(PlaybackTelemetry.compatibleEdition(movie, alternate, 10144220)).assertFalse();
    });

    it('serializes_resume_after_the_audio_switch_and_waits_for_rendering', 0, () => {
      const gate = new SoftSeekGate();
      gate.begin(57760, 0);
      gate.seekComplete();
      expect(gate.next(0, 150, true)).assertEqual('wait');
      expect(gate.next(0, 300, false)).assertEqual('seek');
      expect(gate.next(57760, 500, false)).assertEqual('wait');
      gate.frame();
      expect(gate.next(57760, 600, false)).assertEqual('wait');
      gate.seekComplete();
      expect(gate.next(52830, 1400, false)).assertEqual('advance');
      expect(gate.next(57620, 3000, false)).assertEqual('ready');
    });

    it('retries_a_stale_zero_once_and_bounds_waiting_on_a_nonseekable_stream', 0, () => {
      const gate = new SoftSeekGate();
      gate.begin(118000, 0);
      expect(gate.next(0, 0, false)).assertEqual('seek');
      gate.frame();
      gate.seekComplete();
      expect(gate.next(0, 200, false)).assertEqual('seek');
      gate.seekComplete();
      expect(gate.next(0, 800, false)).assertEqual('timeout');
      gate.begin(0, 1000);
      expect(gate.next(0, 1100, false)).assertEqual('wait');
      expect(gate.next(0, 10001, false)).assertEqual('timeout');
    });

    it('releases_first_playback_only_after_the_render_event', 0, () => {
      const gate = new SoftSeekGate();
      gate.begin(0, 40);
      expect(gate.next(0, 400, false)).assertEqual('wait');
      gate.frame();
      expect(gate.next(110, 510, false)).assertEqual('ready');
    });

    it('uses_container_indices_instead_of_audio_and_subtitle_ordinals', 0, () => {
      const result = SoftTrackCatalog.fromMetadata('{"streams":[{"type":"video"},{"type":"audio","language":"eng"},' +
        '{"type":"attachment"},{"index":5,"codec_type":"audio","codec_name":"ac3","language":"chi"},' +
        '{"index":7,"type":"timedtext","codec_name":"subrip"},{"index":7,"type":"audio"},{"index":-1,"type":"audio"}]}');
      expect(result.length).assertEqual(3);
      expect(result[0].index).assertEqual(1);
      expect(result[1].index).assertEqual(5);
      expect(result[1].label).assertEqual('中文 · 音轨 2');
      expect(result[1].codec).assertEqual('ac3');
      expect(result[2].kind).assertEqual('subtitle');
      expect(result[2].index).assertEqual(7);
    });

    it('keeps_invalid_decoder_metadata_out_of_the_track_list', 0, () => {
      expect(SoftTrackCatalog.fromMetadata('video: hevc').length).assertEqual(0);
      expect(SoftTrackCatalog.fromMetadata('{').length).assertEqual(0);
      expect(SoftTrackCatalog.fromMetadata('{"streams":null}').length).assertEqual(0);
    });

    it('retains_text_after_decoder_clear_until_the_delayed_end', 0, () => {
      const timeline = new SoftTextTimeline();
      timeline.push('{\\i1}One\\NTwo', 1000);
      timeline.push('', 2500);
      timeline.push('Next', 3000);
      expect(timeline.at(1999, 1000) === null).assertTrue();
      expect(timeline.at(3000, 1000)?.text).assertEqual('One\nTwo');
      expect(timeline.at(3500, 1000) === null).assertTrue();
      expect(timeline.at(4000, 1000)?.text).assertEqual('Next');
      timeline.reset();
      expect(timeline.at(4000, 1000) === null).assertTrue();
    });

    it('drops_stale_text_on_rewind_or_missing_clear_event', 0, () => {
      const timeline = new SoftTextTimeline();
      timeline.push('Old', 3000);
      timeline.push('New', 1000);
      expect(timeline.at(4000, 0)?.text).assertEqual('New');
      expect(timeline.at(31000, 0) === null).assertTrue();
    });

    it('lifts_subtitles_only_by_the_overlap_with_visible_controls', 0, () => {
      const picture: PictureRect = { leftVp: 0, topVp: 40, widthVp: 640, heightVp: 360 };
      expect(subtitleClearance(picture, 440, 0)).assertEqual(16);
      expect(subtitleClearance(picture, 440, 40)).assertEqual(16);
      expect(subtitleClearance(picture, 440, 104)).assertEqual(80);
      expect(subtitleClearance(picture, 440, 440)).assertEqual(312);
    });

    it('clamps_video_zoom_and_handles_non_finite', 0, () => {
      expect(clampVideoZoom(0.1)).assertEqual(0.5);
      expect(clampVideoZoom(-2)).assertEqual(0.5);
      expect(clampVideoZoom(0.5)).assertEqual(0.5);
      expect(clampVideoZoom(1.234)).assertEqual(1.23);
      expect(clampVideoZoom(3.0)).assertEqual(3.0);
      expect(clampVideoZoom(4.8)).assertEqual(3.0);
      expect(clampVideoZoom(Number.NaN)).assertEqual(1.0);
      expect(clampVideoZoom(Number.POSITIVE_INFINITY)).assertEqual(1.0);
    });

    it('cycles_and_normalizes_video_rotation', 0, () => {
      expect(nextVideoRotation(0)).assertEqual(90);
      expect(nextVideoRotation(90)).assertEqual(180);
      expect(nextVideoRotation(180)).assertEqual(270);
      expect(nextVideoRotation(270)).assertEqual(0);
      expect(nextVideoRotation(360)).assertEqual(90);
      expect(nextVideoRotation(-90)).assertEqual(0);
      expect(nextVideoRotation(Number.NaN)).assertEqual(90);
    });

    it('computes_rotation_fit_scale_and_aligned_picture_rect', 0, () => {
      // 0 and 180 keep scale = 1
      expect(computeRotationFitScale(800, 400, 711, 400, 0)).assertEqual(1);
      expect(computeRotationFitScale(800, 400, 711, 400, 180)).assertEqual(1);

      // Landscape 800x400 with 16:9 rotated 90 deg must shrink to fit height 400
      const fitLandscape = computeRotationFitScale(800, 400, 800, 450, 90);
      expect(Math.abs(fitLandscape - 0.5) < 0.001).assertTrue();

      // Portrait 360x780 with 16:9 (360x202.5) rotated 270 deg fills width 360
      const fitPortrait = computeRotationFitScale(360, 780, 360, 202.5, 270);
      expect(Math.abs(fitPortrait - (360 / 202.5)) < 0.001).assertTrue();

      // Aligned rect at 1.0x 0 deg matches letterbox
      const rectNormal = computeAlignedPictureRect(800, 400, 16 / 9, 1.0, 0);
      expect(Math.abs(rectNormal.heightVp - 400) < 0.1).assertTrue();
      expect(Math.abs(rectNormal.widthVp - 711.11) < 0.5).assertTrue();

      // Zoom 2.0x clamps to clipped viewport bounds
      const rectZoomed = computeAlignedPictureRect(800, 400, 16 / 9, 2.0, 0);
      expect(rectZoomed.leftVp).assertEqual(0);
      expect(rectZoomed.topVp).assertEqual(0);
      expect(rectZoomed.widthVp).assertEqual(800);
      expect(rectZoomed.heightVp).assertEqual(400);

      // Zoom 0.5x centers picture at half size
      const rectOut = computeAlignedPictureRect(800, 400, 16 / 9, 0.5, 0);
      expect(Math.abs(rectOut.heightVp - 200) < 0.1).assertTrue();
      expect(Math.abs(rectOut.topVp - 100) < 0.1).assertTrue();

      // Non-finite and zero/negative guards in computeRotationFitScale
      expect(computeRotationFitScale(800, 400, 711, 400, Number.NaN)).assertEqual(1);
      expect(computeRotationFitScale(0, 400, 711, 400, 90)).assertEqual(1);
      expect(computeRotationFitScale(800, -1, 711, 400, 270)).assertEqual(1);
      expect(computeRotationFitScale(Number.POSITIVE_INFINITY, 400, 711, 400, 90)).assertEqual(1);
      expect(computeRotationFitScale(800, 400, 0, 400, 90)).assertEqual(1);
      expect(computeRotationFitScale(800, 400, 711, Number.NaN, 90)).assertEqual(1);

      // Non-finite / non-positive viewport & aspect guards in computeAlignedPictureRect
      const infVp = computeAlignedPictureRect(Number.POSITIVE_INFINITY, 780, 16 / 9, 1.0, 0);
      expect(Number.isFinite(infVp.leftVp)).assertTrue();
      expect(infVp.widthVp).assertEqual(360);
      expect(Math.abs(infVp.heightVp - 202.5) < 0.1).assertTrue();

      const zeroVp = computeAlignedPictureRect(0, -100, undefined, 1.0, 0);
      expect(zeroVp.leftVp).assertEqual(0);
      expect(zeroVp.topVp).assertEqual(0);
      expect(zeroVp.widthVp).assertEqual(360);
      expect(zeroVp.heightVp).assertEqual(780);

      const infAspect = computeAlignedPictureRect(800, 400, Number.POSITIVE_INFINITY, 1.0, 0);
      expect(Math.abs(infAspect.heightVp - 400) < 0.1).assertTrue();
      expect(Math.abs(infAspect.widthVp - 711.11) < 0.5).assertTrue();

      const badAspect = computeAlignedPictureRect(800, 400, -1, 1.0, Number.NaN);
      expect(Math.abs(badAspect.heightVp - 400) < 0.1).assertTrue();
      expect(Math.abs(badAspect.widthVp - 711.11) < 0.5).assertTrue();

      const rot90 = computeAlignedPictureRect(360, 780, 16 / 9, 1.0, 90);
      expect(Math.abs(rot90.widthVp - 360) < 0.5).assertTrue();
      expect(Math.abs(rot90.heightVp - 640) < 0.5).assertTrue();
    });

    it('clamps_and_snaps_audio_delay_ms', 0, () => {
      expect(clampAudioDelayMs(-5000)).assertEqual(-2000);
      expect(clampAudioDelayMs(5000)).assertEqual(2000);
      expect(clampAudioDelayMs(26)).assertEqual(50);
      expect(clampAudioDelayMs(24)).assertEqual(0);
      expect(clampAudioDelayMs(-26)).assertEqual(-50);
      const negZero = clampAudioDelayMs(-24);
      expect(negZero === 0 && 1 / negZero > 0).assertTrue();
      expect(clampAudioDelayMs(Number.NaN)).assertEqual(0);

      expect(formatAudioDelayLabel(0)).assertEqual('0ms');
      expect(formatAudioDelayLabel(150)).assertEqual('+150ms');
      expect(formatAudioDelayLabel(-200)).assertEqual('-200ms');
    });

    it('clamps_volume_gain_and_computes_effective_volume', 0, () => {
      expect(clampVolumeGainPct(50)).assertEqual(100);
      expect(clampVolumeGainPct(100)).assertEqual(100);
      expect(clampVolumeGainPct(125.6)).assertEqual(126);
      expect(clampVolumeGainPct(250)).assertEqual(200);
      expect(clampVolumeGainPct(Number.NaN)).assertEqual(100);

      expect(computeEffectivePlayerVolume(0.8, true, 200)).assertEqual(0);
      expect(computeEffectivePlayerVolume(0.5, false, 150)).assertEqual(0.75);
      expect(computeEffectivePlayerVolume(1.0, false, 200)).assertEqual(1.0);
      expect(computeEffectivePlayerVolume(0.4, false, 200)).assertEqual(0.8);
      expect(computeEffectivePlayerVolume(Number.NaN, false, 100)).assertEqual(1.0);
    });

    it('resolves_long_press_action_with_mask_zone_coordination', 0, () => {
      // Locked or adjusting always yields none
      expect(resolveLongPressAction(true, false, true)).assertEqual('none');
      expect(resolveLongPressAction(false, true, false)).assertEqual('none');
      expect(resolveLongPressAction(true, true, false, true)).assertEqual('none');

      // 3-arg contract compatibility
      expect(resolveLongPressAction(true, false, false)).assertEqual('peek_mask');
      expect(resolveLongPressAction(false, false, false)).assertEqual('speed_boost');

      // Zone-aware coordination when mask is enabled
      expect(resolveLongPressAction(true, false, false, true)).assertEqual('peek_mask');
      expect(resolveLongPressAction(true, false, false, false)).assertEqual('speed_boost');

      const pic: PictureRect = { leftVp: 0, topVp: 100, widthVp: 400, heightVp: 200 };
      // Band [0.78, 0.96] -> y in [256, 292], with 24vp pad -> [232, 316]
      expect(isPointInMaskZone(270, pic, 0.78, 0.96)).assertTrue();
      expect(isPointInMaskZone(235, pic, 0.78, 0.96)).assertTrue();
      expect(isPointInMaskZone(150, pic, 0.78, 0.96)).assertFalse();
      expect(isPointInMaskZone(-1, pic, 0.78, 0.96)).assertFalse();
      expect(isPointInMaskZone(270, pic, Number.NaN, Number.NaN, -5)).assertTrue();
    });

    it('controls_ab_loop_state_and_cooldown', 0, () => {
      const ab = new AbLoopController();
      expect(ab.isActive()).assertFalse();
      expect(ab.setB(5000)).assertFalse();

      ab.setA(10000);
      expect(ab.pointAMs).assertEqual(10000);
      ab.setA(Number.NaN);
      expect(ab.pointAMs).assertEqual(10000);
      expect(ab.setB(10000)).assertFalse();
      expect(ab.setB(8000)).assertFalse();
      expect(ab.setB(Number.NaN)).assertFalse();
      expect(ab.setB(20000)).assertTrue();
      expect(ab.isActive()).assertTrue();

      // Direct trigger without nowMs
      expect(ab.shouldTriggerLoop(19999)).assertFalse();
      expect(ab.shouldTriggerLoop(20000)).assertTrue();
      expect(ab.shouldTriggerLoop(20050, Number.NaN)).assertFalse();
      expect(ab.shouldTriggerLoop(20050, Number.POSITIVE_INFINITY)).assertFalse();

      // Cooldown trigger with nowMs
      expect(ab.shouldTriggerLoop(20050, 1000)).assertTrue();
      expect(ab.shouldTriggerLoop(20100, 1500)).assertFalse();
      expect(ab.shouldTriggerLoop(20100, 1800)).assertTrue();

      // Setting A >= B invalidates stale B
      ab.setA(25000);
      expect(ab.pointBMs).assertEqual(-1);
      expect(ab.isActive()).assertFalse();

      ab.setB(30000);
      expect(ab.isActive()).assertTrue();
      ab.clear();
      expect(ab.pointAMs).assertEqual(-1);
      expect(ab.pointBMs).assertEqual(-1);
      expect(ab.isActive()).assertFalse();
    });

    it('controls_sleep_timer_modes_countdown_and_episode_end', 0, () => {
      const timer = new SleepTimerController();
      expect(timer.mode).assertEqual('off');
      expect(timer.tick(1000)).assertFalse();
      expect(timer.onEpisodeComplete()).assertFalse();

      const t0 = 1000000;
      timer.arm('15m', t0);
      expect(timer.remainingSeconds(t0)).assertEqual(900);
      expect(timer.tick(t0 + 899999)).assertFalse();
      expect(timer.tick(t0 + 900000)).assertTrue();
      expect(timer.mode).assertEqual('off');
      expect(timer.remainingSeconds(t0 + 900000)).assertEqual(0);

      timer.arm('30m', t0);
      expect(timer.remainingSeconds(t0)).assertEqual(1800);
      timer.arm('60m', t0);
      expect(timer.remainingSeconds(t0)).assertEqual(3600);

      timer.arm('episode', t0);
      expect(timer.remainingSeconds(t0)).assertEqual(0);
      expect(timer.tick(t0 + 99999999)).assertFalse();
      expect(timer.onEpisodeComplete()).assertTrue();
      expect(timer.mode).assertEqual('off');
      expect(timer.onEpisodeComplete()).assertFalse();

      // Negative and zero epoch edge cases
      timer.arm('15m', -1000000);
      expect(timer.deadlineMs).assertEqual(-100000);
      expect(timer.remainingSeconds(-1000000)).assertEqual(900);
      expect(timer.tick(-100001)).assertFalse();
      expect(timer.tick(-100000)).assertTrue();
      expect(timer.mode).assertEqual('off');
      expect(timer.remainingSeconds(-100000)).assertEqual(0);

      timer.arm('15m', -900000);
      expect(timer.deadlineMs).assertEqual(0);
      expect(timer.remainingSeconds(-900000)).assertEqual(900);
      expect(timer.tick(0)).assertTrue();
      expect(timer.mode).assertEqual('off');

      // Non-finite nowMs fallback and disarm
      timer.arm('15m', Number.NaN);
      expect(timer.remainingSeconds(Number.NaN) > 0).assertTrue();
      expect(timer.tick(Number.NaN)).assertFalse();
      timer.arm('off');
      expect(timer.remainingSeconds(0)).assertEqual(0);

      expect(formatSleepTimerRemain(-5)).assertEqual('00:00');
      expect(formatSleepTimerRemain(0)).assertEqual('00:00');
      expect(formatSleepTimerRemain(65)).assertEqual('01:05');
      expect(formatSleepTimerRemain(3661)).assertEqual('1:01:01');
    });
  });
}
