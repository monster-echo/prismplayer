import { describe, it, expect } from '@ohos/hypium';
import { AppConstants } from '../main/ets/common/Constants';
import { Formatters } from '../main/ets/common/Formatters';
import { MediaItem, MediaSource, MediaSourceType, SeriesGroup, WatchHistoryRecord } from '../main/ets/common/Types';
import { DouyinClient } from '../main/ets/services/DouyinClient';
import { EmbyClient, EmbySessionContext } from '../main/ets/services/EmbyClient';
import { IptvClient } from '../main/ets/services/IptvClient';
import { LocalFileClient } from '../main/ets/services/LocalFileClient';
import { Layout } from '../main/ets/common/Layout';
import { LibraryCatalog } from '../main/ets/services/LibraryCatalog';
import { LocalFolderGroup, LocalVideoIndex } from '../main/ets/services/LocalVideoIndex';
import { NfoParser } from '../main/ets/services/NfoParser';
import { PlexClient } from '../main/ets/services/PlexClient';
import { RemoteSourceClient } from '../main/ets/services/RemoteSourceClient';
import { S3Client } from '../main/ets/services/S3Client';
import { SmbClient } from '../main/ets/services/SmbClient';
import { SubtitleEngine } from '../main/ets/services/SubtitleEngine';
import { OnlineSubtitleResult, SubtitleService } from '../main/ets/services/SubtitleService';
import { WebDavClient } from '../main/ets/services/WebDavClient';
import { YouTubeClient } from '../main/ets/services/YouTubeClient';

export default function localUnitTest() {
  describe('PrismPlayerCoreUnitTests', () => {
    it('resumes_only_unfinished_playable_positions', 0, () => {
      const rec: WatchHistoryRecord = {
        itemId: 'm1', title: '', subtitleLabel: '', posterUrl: '', streamUrl: '', sourceId: '',
        positionMs: 5000, durationMs: 100000, audioTrackIndex: -1, subtitleTrackIndex: -1,
        subtitleDelayMs: 0, playbackRate: 1, maskEnabled: -1, maskYTop: 0, maskYBottom: 1,
        updatedAt: 0, finished: false
      };
      const history = LibraryCatalog.buildHistoryMap([rec]);
      expect(LibraryCatalog.resumePosition()).assertEqual(0);
      expect(LibraryCatalog.resumePosition(rec)).assertEqual(0);
      expect(LibraryCatalog.matchesWatchFilter('m1', 'in_progress', history)).assertFalse();
      rec.positionMs = 5001;
      expect(LibraryCatalog.resumePosition(rec)).assertEqual(5001);
      expect(LibraryCatalog.matchesWatchFilter('m1', 'in_progress', history)).assertTrue();
      rec.finished = true;
      expect(LibraryCatalog.resumePosition(rec)).assertEqual(0);
      rec.finished = false;
      rec.positionMs = rec.durationMs;
      expect(LibraryCatalog.resumePosition(rec)).assertEqual(0);
      rec.positionMs = Number.NaN;
      expect(LibraryCatalog.resumePosition(rec)).assertEqual(0);
    });

    it('does_not_reserve_a_sidebar_on_phones', 0, () => {
      const width = Layout.contentWidth(440, 'sm', Layout.sidebarWidth('sm', false));
      expect(width).assertEqual(400);
      expect(Layout.cardColumns(width, 92, 12, 7)).assertEqual(3);
      expect(Layout.sidebarWidth('md', false)).assertEqual(Layout.RAIL_WIDTH);
      expect(Layout.sidebarWidth('lg', false)).assertEqual(Layout.SIDEBAR_LG);
    });

    it('parses_movie_and_tv_filenames', 0, () => {
      const movie = Formatters.parseMediaFilename('Dune.Part.Two.2024.2160p.WEB-DL.H265.HDR.mkv');
      expect(movie.mediaType).assertEqual('movie');
      expect(movie.cleanTitle).assertEqual('Dune Part Two');
      expect(movie.year).assertEqual(2024);
      expect(movie.qualityTag.includes('4K')).assertTrue();
      expect(movie.qualityTag.includes('HEVC')).assertTrue();

      const tv = Formatters.parseMediaFilename('Severance.S02E05.1080p.BluRay.x265.mkv');
      expect(tv.mediaType).assertEqual('episode');
      expect(tv.cleanTitle).assertEqual('Severance');
      expect(tv.seasonNo).assertEqual(2);
      expect(tv.episodeNo).assertEqual(5);

      const cnTv = Formatters.parseMediaFilename('三体 第12集 4K.mp4');
      expect(cnTv.mediaType).assertEqual('episode');
      expect(cnTv.episodeNo).assertEqual(12);
    });

    it('encodes_basic_auth_header', 0, () => {
      const hdr = Formatters.buildBasicAuthHeader('admin', 'pass123');
      expect(hdr).assertEqual('Basic YWRtaW46cGFzczEyMw==');
    });

    it('builds_local_picker_child_paths', 0, () => {
      // Picker 授权目录是 URI，必须走 fd 枚举；沙箱路径才可以直接 listFile
      expect(LocalFileClient.isPickerUri('file://docs/storage/Users/currentUser/Download')).assertTrue();
      expect(LocalFileClient.isPickerUri('content://media/external/video/1')).assertTrue();
      expect(LocalFileClient.isPickerUri('/data/storage/el2/base/haps/entry/files/music')).assertFalse();
      // 子路径拼接不能把 URI 的协议头或结尾斜杠弄丢；URI 里的文件名必须编码
      expect(LocalFileClient.joinChildPath('file://docs/a/Download/', '电影'))
        .assertEqual('file://docs/a/Download/%E7%94%B5%E5%BD%B1');
      expect(LocalFileClient.joinChildPath('file://docs/a/Download', 'a.mp4'))
        .assertEqual('file://docs/a/Download/a.mp4');
      // `#` 不编码会被当成 URI fragment，stat 会落到父目录（扫描把文件当目录的根因）
      expect(LocalFileClient.joinChildPath('file://docs/a/Download', '# 说明.txt'))
        .assertEqual('file://docs/a/Download/%23%20%E8%AF%B4%E6%98%8E.txt');
      expect(LocalFileClient.joinChildPath('/', 'a.mp4')).assertEqual('/a.mp4');
      // 沙箱路径不是 URI，`#` 和中文都保持原样
      expect(LocalFileClient.joinChildPath('/data/files/music', '# 说明.txt'))
        .assertEqual('/data/files/music/# 说明.txt');
    });

    it('routes_only_remote_streams_through_range_proxy', 0, () => {
      const makeSource = (type: MediaSourceType): MediaSource => {
        return {
          id: 's1',
          name: 'test',
          type: type,
          baseUrl: 'smb://nas/share',
          rootPath: '/',
          username: 'u',
          password: '',
          allowInsecureTls: false,
          cacheAlist302: false,
          createdAt: 0,
          lastScannedAt: 0
        };
      };

      expect(RemoteSourceClient.needsRangeProxy('smb://nas/Movies/a.mkv')).assertTrue();
      expect(RemoteSourceClient.needsRangeProxy('smb://nas/Movies/a.mkv', makeSource('smb'))).assertTrue();
      expect(RemoteSourceClient.needsRangeProxy('https://dav.local/a.mkv', makeSource('webdav'))).assertTrue();
      expect(RemoteSourceClient.needsRangeProxy('https://plex.local/a.mkv', makeSource('plex'))).assertFalse();
      // 已离线保存：沙箱路径即使仍关联 SMB/WebDAV 片源也不能套代理
      expect(RemoteSourceClient.needsRangeProxy(
        '/data/storage/el2/base/haps/entry/files/saved_videos/a.mkv', makeSource('smb'))).assertFalse();
      expect(RemoteSourceClient.needsRangeProxy(
        'file:///data/storage/el2/base/haps/entry/files/saved_videos/a.mkv', makeSource('webdav'))).assertFalse();
    });

    it('parses_webdav_propfind_xml', 0, () => {
      const xml = `<?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/Movies/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/SciFi/</D:href>
            <D:propstat><D:prop><D:displayname>SciFi</D:displayname><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/Interstellar.2014.2160p.mkv</D:href>
            <D:propstat><D:prop><D:getcontentlength>4294967296</D:getcontentlength></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/Interstellar.2014.2160p.ass</D:href>
            <D:propstat><D:prop><D:getcontentlength>81920</D:getcontentlength></D:prop></D:propstat>
          </D:response>
        </D:multistatus>`;

      const entries = WebDavClient.parsePropfindXml(xml, 'https://nas.local:5244/dav', '/Movies');
      expect(entries.length).assertEqual(3);
      expect(entries[0].isDirectory).assertTrue();
      expect(entries[0].name).assertEqual('SciFi');
      expect(entries[1].isSubtitle).assertTrue();
      expect(entries[2].isVideo).assertTrue();
      expect(entries[2].size).assertEqual(4294967296);
    });

    it('parses_kodi_nfo_metadata', 0, () => {
      const nfo = `<movie>
        <title><![CDATA[星际穿越]]></title>
        <originaltitle>Interstellar</originaltitle>
        <year>2014</year>
        <rating>9.3</rating>
        <tmdbid>157336</tmdbid>
        <plot>A team of explorers travel through a wormhole in space.</plot>
      </movie>`;
      const meta = NfoParser.parse(nfo);
      expect(meta !== null).assertTrue();
      expect(meta!.title).assertEqual('星际穿越');
      expect(meta!.year).assertEqual(2014);
      expect(meta!.tmdbId).assertEqual(157336);
    });

    it('parses_ass_subtitles_and_binary_search_with_delay', 0, () => {
      const ass = `[Script Info]
Title: Test
[V4+ Styles]
Format: Name, PrimaryColour, Bold, Italic, Alignment
Style: Default,&H00FFAA00,0,0,2
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:02.00,0:00:05.00,Default,,0,0,0,,{\\an8\\b1}Hello\\NWorld`;

      const track = SubtitleEngine.parse(ass, 'test.ass', 'test.ass');
      expect(track.format).assertEqual('ass');
      expect(track.cues.length).assertEqual(1);
      expect(track.cues[0].alignment).assertEqual(8);
      expect(track.cues[0].isBold).assertTrue();
      expect(track.cues[0].colorHex).assertEqual('#00AAFF');
      expect(track.cues[0].text).assertEqual('Hello\nWorld');

      const activeAt3s = SubtitleEngine.findActiveCues(track.cues, 3000, 0);
      expect(activeAt3s.length).assertEqual(1);

      const shiftedOut = SubtitleEngine.findActiveCues(track.cues, 3000, 1500);
      expect(shiftedOut.length).assertEqual(0);
    });

    it('parses_bom_bilingual_ass_and_encodes_nas_webdav_urls', 0, () => {
      const bomAss = `\uFEFF[Script Info]
ScriptType: v4.00+
[V4+ Styles]
Format: Name, PrimaryColour, Bold, Italic, Alignment
Style: Default,&H00E0E0E0,0,0,2
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:02:20.53,0:02:22.66,Default,,0000,0000,0000,,{\\fn华文楷体\\fs20\\1c&HE0E0E0&}关于这个世界{\\r}\\N{\\fnCronos Pro Subhead\\fs14\\1c&H3CF1F3&}A lot of stuff{\\r}`;

      const track = SubtitleEngine.parse(bomAss, 'Manchester.zh.ass', 'Manchester.zh.ass');
      expect(track.format).assertEqual('ass');
      expect(track.cues.length).assertEqual(1);
      expect(track.cues[0].text).assertEqual('关于这个世界\nA lot of stuff');

      const encoded = WebDavClient.joinRemoteFileUrl(
        'http://100.100.131.63:15244/dav',
        '/dav/movie/Interstellar (2014)/sample-Interstellar.mkv'
      );
      expect(encoded.includes('Interstellar%20(2014)')).assertTrue();
    });

    it('maps_raw_errors_to_friendly_copy', 0, () => {
      const netMsg = Formatters.toFriendlyError('what=-10000, extra=0', true);
      expect(netMsg.includes('-10000')).assertFalse();
      expect(netMsg.includes('片源服务器')).assertTrue();

      const authMsg = Formatters.toFriendlyError('WebDAV HTTP 401');
      expect(authMsg.includes('401')).assertFalse();
      expect(authMsg.includes('鉴权') || authMsg.includes('账号')).assertTrue();

      const localAuth = Formatters.toFriendlyError('本机文件夹授权已失效，请重新选择文件夹');
      expect(localAuth.includes('本机文件夹')).assertTrue();
      expect(localAuth.includes('重新选择')).assertTrue();
    });

    it('parses_smb_and_plex_source_configs', 0, () => {
      const parsedSmb = SmbClient.parseSource({
        id: 'smb1',
        name: 'nas-ruan',
        type: 'smb',
        baseUrl: 'smb://100.100.131.63/homes',
        rootPath: '/rw/download/movie',
        username: 'admin',
        password: 'pw',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      });
      expect(parsedSmb.host).assertEqual('100.100.131.63');
      expect(parsedSmb.port).assertEqual(445);
      expect(parsedSmb.share).assertEqual('homes');
      expect(parsedSmb.relPath).assertEqual('/rw/download/movie');

      const parsedPlainIp = SmbClient.parseSource({
        id: 'smb2',
        name: 'nas-ruan',
        type: 'smb',
        baseUrl: '100.100.131.63:445',
        rootPath: '/homes/rw/download/movie',
        username: 'admin',
        password: 'pw',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      });
      expect(parsedPlainIp.share).assertEqual('homes');
      expect(parsedPlainIp.relPath).assertEqual('/rw/download/movie');

      expect(PlexClient.normalizeBaseUrl('100.100.131.63')).assertEqual('http://100.100.131.63:32400');
      const tokenUrl = PlexClient.appendToken('http://100.100.131.63:32400', '/library/parts/1/file.mkv', 'tok123');
      expect(tokenUrl).assertEqual('http://100.100.131.63:32400/library/parts/1/file.mkv?X-Plex-Token=tok123');
    });

    it('s3_sigv4_signing_presign_and_list_xml', 0, () => {
      expect(S3Client.sha256Hex('abc')).assertEqual(
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
      );
      expect(S3Client.inferRegionFromHost('my.r2.cloudflarestorage.com')).assertEqual('auto');
      expect(S3Client.inferRegionFromHost('s3.ap-southeast-1.amazonaws.com')).assertEqual('ap-southeast-1');

      const s3Src: MediaSource = {
        id: 's3_1',
        name: 'Cloud S3',
        type: 's3',
        baseUrl: 'https://s3.us-east-1.amazonaws.com/cinema-bucket',
        rootPath: '/',
        username: 'AKIAIOSFODNN7EXAMPLE',
        password: 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY',
        allowInsecureTls: false,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0,
        extraConfig: '{"region":"us-east-1","usePathStyle":true}'
      };
      const signed = S3Client.buildPresignedGetUrl(
        s3Src,
        'movies/Dune (2021).mkv',
        3600,
        new Date(Date.UTC(2026, 10, 19, 0, 0, 0))
      );
      expect(signed.includes('X-Amz-Algorithm=AWS4-HMAC-SHA256')).assertTrue();
      expect(signed.includes('X-Amz-SignedHeaders=host')).assertTrue();
      expect(signed.includes('X-Amz-Signature=')).assertTrue();
      expect(signed.includes('/cinema-bucket/movies/Dune%20%282021%29.mkv')).assertTrue();

      const listXml = `<?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult>
          <CommonPrefixes><Prefix>movies/SciFi/</Prefix></CommonPrefixes>
          <Contents><Key>movies/Dune.2021.1080p.mkv</Key><Size>4294967296</Size><LastModified>2026-11-18T12:00:00.000Z</LastModified></Contents>
          <Contents><Key>movies/Dune.2021.1080p.srt</Key><Size>65536</Size><LastModified>2026-11-18T12:00:00.000Z</LastModified></Contents>
        </ListBucketResult>`;
      const entries = S3Client.parseListObjectsXml(listXml, 'movies/');
      expect(entries.length).assertEqual(3);
      expect(entries[0].isDirectory).assertTrue();
      expect(entries[0].name).assertEqual('SciFi');
      expect(entries[1].isVideo).assertTrue();
      expect(entries[1].fullUrl).assertEqual('s3:///movies/Dune.2021.1080p.mkv');
      expect(entries[2].isSubtitle).assertTrue();
    });

    it('youtube_target_and_rss_parsing', 0, () => {
      expect(YouTubeClient.extractVideoId('https://youtu.be/aqz-KE-bpKQ?t=10')).assertEqual('aqz-KE-bpKQ');
      expect(YouTubeClient.extractVideoId('youtube://watch?v=dQw4w9WgXcQ')).assertEqual('dQw4w9WgXcQ');
      expect(YouTubeClient.parseTarget('https://www.youtube.com/@TED').kind).assertEqual('handle');
      expect(YouTubeClient.parseTarget('https://www.youtube.com/playlist?list=PL12345').kind).assertEqual('playlist');

      const rssXml = `<feed>
        <author><name>Blender Foundation</name></author>
        <entry>
          <yt:videoId>aqz-KE-bpKQ</yt:videoId>
          <title>Big Buck Bunny 60fps 4K</title>
          <published>2024-05-01T10:00:00+00:00</published>
          <media:thumbnail url="https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg"/>
          <media:description>Open movie showcase</media:description>
        </entry>
      </feed>`;
      const vids = YouTubeClient.parseRssXml(rssXml);
      expect(vids.length).assertEqual(1);
      expect(vids[0].videoId).assertEqual('aqz-KE-bpKQ');
      expect(vids[0].title).assertEqual('Big Buck Bunny 60fps 4K');
      expect(vids[0].author).assertEqual('Blender Foundation');
    });

    it('iptv_m3u_html_and_emby_helpers', 0, () => {
      const m3u = `#EXTM3U
#EXTINF:-1 tvg-logo="https://img.example/cctv.png" group-title="央视新闻",CCTV-13 新闻
https://live.example.com/cctv13/index.m3u8
#EXTINF:-1 group-title="电影频道",4K 测试频道
https://cdn.example.com/cinema.mp4`;
      const channels = IptvClient.parseM3uPlaylist(m3u);
      expect(channels.length).assertEqual(2);
      expect(channels[0].group).assertEqual('央视新闻');
      expect(channels[0].name).assertEqual('CCTV-13 新闻');
      expect(channels[1].url).assertEqual('https://cdn.example.com/cinema.mp4');

      const htmlIdx = `<html><body><a href="../">../</a><a href="Series/">Series/</a><a href="Movie.2024.mp4">Movie.2024.mp4</a><a href="Movie.2024.ass">Movie.2024.ass</a></body></html>`;
      const entries = IptvClient.parseHtmlDirectoryIndex(htmlIdx, 'http://192.168.1.10:8080/media/');
      expect(entries.length).assertEqual(3);
      expect(entries[0].isDirectory).assertTrue();
      expect(entries[1].isVideo).assertTrue();
      expect(entries[2].isSubtitle).assertTrue();

      expect(EmbyClient.normalizeBaseUrl('192.168.1.10:8096/')).assertEqual('http://192.168.1.10:8096');
      const embyCtx: EmbySessionContext = { baseUrl: 'http://nas:8096', token: 'tok99', userId: 'u1' };
      expect(EmbyClient.buildStreamUrl(embyCtx, '42'))
        .assertEqual('http://nas:8096/Videos/42/stream?Static=true&api_key=tok99');
    });

    it('douyin_share_text_router_data_and_watermark_free_url', 0, () => {
      const shareCopy =
        '7.46 复制打开抖音，看看【风光摄影师的作品】航拍川西雪山日照金山 4K 原片 https://v.douyin.com/iY8xYz12/ 08/19 e@o.Pk';
      const parsed = DouyinClient.parseShareText(shareCopy);
      expect(parsed.author).assertEqual('风光摄影师');
      expect(parsed.title).assertEqual('航拍川西雪山日照金山 4K 原片');
      expect(parsed.shareUrl).assertEqual('https://v.douyin.com/iY8xYz12/');

      const userShare =
        '7.97 :6pm rRX:/ Z@Z.mQ 01/22 详细解读电影淮海战役 邱清泉这手徐东大捷玩的很六  https://v.douyin.com/C2Mfnq9YWLs/ 复制此链接，打开Dou音搜索，直接观看视频！';
      const parsedUser = DouyinClient.parseShareText(userShare);
      expect(parsedUser.title).assertEqual('详细解读电影淮海战役 邱清泉这手徐东大捷玩的很六');
      expect(parsedUser.shareUrl).assertEqual('https://v.douyin.com/C2Mfnq9YWLs/');

      expect(DouyinClient.extractAwemeId('https://www.iesdouyin.com/share/video/7391234567890123456/?region=CN'))
        .assertEqual('7391234567890123456');

      const nwm = DouyinClient.toWatermarkFreeUrl(
        'http://aweme.snssdk.com/aweme/v1/playwm/?video_id=v0200fg10000abc'
      );
      expect(nwm).assertEqual('https://aweme.snssdk.com/aweme/v1/play/?video_id=v0200fg10000abc&ratio=1080p&line=0');

      const mockHtml = `<script>window._ROUTER_DATA = {"loaderData":{"video_(id)/page":{"itemId":"7391234567890123456","videoInfoRes":{"item_list":[{"aweme_id":"7391234567890123456","desc":"川西雪山","author":{"nickname":"风光摄影师"},"video":{"duration":18500,"cover":{"url_list":["https://p3.douyinpic.com/cover.jpg"]},"play_addr":{"url_list":["https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v0200fg1"]}}}]}}}}</script>`;
      const info = DouyinClient.parseRouterDataHtml(mockHtml, parsed);
      expect(info !== null).assertTrue();
      expect(info!.awemeId).assertEqual('7391234567890123456');
      expect(info!.playUrl.includes('/play/?video_id=v0200fg1')).assertTrue();
      expect(info!.durationMs).assertEqual(18500);
    });

    it('hardware_supported_formats_pre_routes_hw_and_ffmpeg_engines', 0, () => {
      const mp4Item: MediaItem = {
        id: '1', sourceId: 's1', sourceType: 'webdav', remotePath: '/Movie.2024.1080p.H264.AAC.mp4',
        streamUrl: 'https://cdn.example.com/Movie.2024.1080p.H264.AAC.mp4', fileName: 'Movie.2024.1080p.H264.AAC.mp4',
        fileSize: 100, mediaType: 'movie', seriesKey: '1', seriesTitle: 'Movie', seasonNo: 1, episodeNo: 0,
        title: 'Movie', originalTitle: '', year: 2024, overview: '', posterUrl: '', backdropUrl: '', rating: 8,
        qualityTag: '1080P', tmdbId: 0, durationMs: 0, subtitleUrl: '', addedAt: 0
      };
      const mkvDtsItem: MediaItem = {
        id: '2', sourceId: 's1', sourceType: 'smb', remotePath: '/Fireflies.in.the.Sun.2021.2160p.WEB-DL.H265.DDP5.1.Atmos.mkv',
        streamUrl: 'smb://100.100.131.63/homes/rw/download/movie/Fireflies.mkv',
        fileName: 'Fireflies.in.the.Sun.2021.2160p.WEB-DL.H265.DDP5.1.Atmos.mkv',
        fileSize: 100, mediaType: 'movie', seriesKey: '2', seriesTitle: 'Fireflies', seasonNo: 1, episodeNo: 0,
        title: '误杀 2', originalTitle: '', year: 2021, overview: '', posterUrl: '', backdropUrl: '', rating: 8,
        qualityTag: '4K · HEVC', tmdbId: 0, durationMs: 0, subtitleUrl: '', addedAt: 0
      };
      const aviXvidItem: MediaItem = {
        id: '3', sourceId: 's1', sourceType: 'plex', remotePath: '/Earth.Girls.Are.Easy.DVDrip.Xvid.AC3.avi',
        streamUrl: 'http://100.100.131.63:32400/library/parts/99/file.avi',
        fileName: 'Earth.Girls.Are.Easy.DVDrip.Xvid.AC3.avi',
        fileSize: 100, mediaType: 'movie', seriesKey: '3', seriesTitle: 'Earth', seasonNo: 1, episodeNo: 0,
        title: 'Earth Girls', originalTitle: '', year: 1988, overview: '', posterUrl: '', backdropUrl: '', rating: 7,
        qualityTag: 'HD', tmdbId: 0, durationMs: 0, subtitleUrl: '', addedAt: 0
      };

      const defaultList = AppConstants.DEFAULT_HARDWARE_SUPPORTED_FORMATS;
      const r1 = Formatters.selectDecodeEngine(mp4Item, true, defaultList);
      expect(r1.engine).assertEqual('native_hw');

      const r2 = Formatters.selectDecodeEngine(mkvDtsItem, true, defaultList);
      expect(r2.engine).assertEqual('ffmpeg_sw');

      const r3 = Formatters.selectDecodeEngine(aviXvidItem, true, defaultList);
      expect(r3.engine).assertEqual('ffmpeg_sw');

      // If user explicitly adds 'mkv' and 'dts' to hardwareSupportedFormats, it routes to native_hw
      const customHw = ['mp4', 'mkv', 'dts'];
      const r4 = Formatters.selectDecodeEngine(mkvDtsItem, true, customHw);
      expect(r4.engine).assertEqual('native_hw');
    });

    it('detects_multilingual_subtitle_filenames_dynamically', 0, () => {
      expect(Formatters.detectSubtitleLanguage('Amelie.2001.fr.srt', 0).label).assertEqual('法文');
      expect(Formatters.detectSubtitleLanguage('Amelie.2001.fre.ass', 1).label).assertEqual('法文');
      expect(Formatters.detectSubtitleLanguage('Spirited.Away.ja.vtt', 2).label).assertEqual('日文');
      expect(Formatters.detectSubtitleLanguage('Movie.zh-CN.chs.ass', 3).label).assertEqual('中文');
      expect(Formatters.detectSubtitleLanguage('Movie.eng.srt', 4).label).assertEqual('英文');
    });

    it('groups_and_sorts_local_videos_by_folder', 0, () => {
      const root = 'file://docs/storage/Users/currentUser/Download';
      const makeItem = (id: string, name: string, path: string, size: number, quality: string,
        addedAt: number, mediaType: 'movie' | 'episode'): MediaItem => {
        return {
          id: id, sourceId: 'local_device', sourceType: 'local', remotePath: path,
          streamUrl: path, fileName: name, fileSize: size, mediaType: mediaType,
          seriesKey: id, seriesTitle: name, seasonNo: 1, episodeNo: 0, title: name,
          originalTitle: '', year: 0, overview: '', posterUrl: '', backdropUrl: '',
          rating: 0, qualityTag: quality, tmdbId: 0, durationMs: 60000,
          subtitleUrl: '', addedAt: addedAt
        };
      };
      const videos: MediaItem[] = [
        makeItem('root', 'root.mp4', `${root}/root.mp4`, 100, '1080P', 1, 'movie'),
        makeItem('a1', 'a.mp4', `${root}/A/a.mp4`, 100, '720P', 2, 'movie'),
        makeItem('a2', 'b.mp4', `${root}/A/b.mp4`, 200, '2160P', 3, 'episode'),
        makeItem('bc', 'c.mp4', `${root}/B%20C/c.mp4`, 50, '1080P', 4, 'movie')
      ];

      expect(LocalVideoIndex.folderPath(videos[0], root)).assertEqual('');
      expect(LocalVideoIndex.folderPath(videos[2], root)).assertEqual('A');
      expect(LocalVideoIndex.folderLabel('', root)).assertEqual('Download');
      expect(LocalVideoIndex.folderPath(videos[3], root)).assertEqual('B C');

      const groups = LocalVideoIndex.groupFolders(videos, root);
      expect(groups.length).assertEqual(3);
      let folderA: LocalFolderGroup | null = null;
      let folderBc: LocalFolderGroup | null = null;
      for (let i = 0; i < groups.length; i++) {
        if (groups[i].path === 'A') folderA = groups[i];
        if (groups[i].path === 'B C') folderBc = groups[i];
      }
      expect(folderA !== null).assertTrue();
      expect(folderA!.items.length).assertEqual(2);
      expect(folderA!.totalSize).assertEqual(300);
      expect(folderBc !== null).assertTrue();
      expect(folderBc!.name).assertEqual('B C');

      const byResolution = LocalVideoIndex.sortVideos(videos, 'resolution');
      expect(byResolution[0].id).assertEqual('a2');
      expect(LocalVideoIndex.filterByType(videos, 'episode').length).assertEqual(1);
    });

    it('filters_and_sorts_catalog_movies_and_series', 0, () => {
      const makeMovie = (id: string, title: string, year: number, rating: number, quality: string,
        sourceId: string, sourceType: MediaSourceType, duration: number, addedAt: number): MediaItem => {
        return {
          id: id, sourceId: sourceId, sourceType: sourceType, remotePath: `/${id}.mp4`,
          streamUrl: `https://x/${id}.mp4`, fileName: `${id}.mp4`, fileSize: 100,
          mediaType: 'movie', seriesKey: id, seriesTitle: title, seasonNo: 1, episodeNo: 0,
          title: title, originalTitle: '', year: year, overview: '', posterUrl: '', backdropUrl: '',
          rating: rating, qualityTag: quality, tmdbId: 0, durationMs: duration,
          subtitleUrl: '', addedAt: addedAt
        };
      };
      const movies: MediaItem[] = [
        makeMovie('m1', 'A', 2023, 7.5, '1080P', 'plex', 'plex', 100, 10),
        makeMovie('m2', 'B', 2015, 8.7, '4K', AppConstants.LOCAL_SOURCE_ID, 'local', 200, 20),
        makeMovie('m3', 'C', 0, 0, '720P', 'plex', 'plex', 50, 5)
      ];

      expect(LibraryCatalog.decadeOf(2024)).assertEqual('2020');
      expect(LibraryCatalog.decadeOf(0)).assertEqual('unknown');
      expect(LibraryCatalog.filterMovies(movies, 'plex', '1080', '2020').length).assertEqual(1);
      expect(LibraryCatalog.filterMovies(movies, 'plex', '1080', '2020')[0].id).assertEqual('m1');
      expect(LibraryCatalog.filterMovies(movies, '', '4k', 'all')[0].id).assertEqual('m2');
      expect(LibraryCatalog.sortItems(movies, 'year')[0].id).assertEqual('m1');
      expect(LibraryCatalog.sortItems(movies, 'rating')[0].id).assertEqual('m2');

      const series: SeriesGroup[] = [
        {
          seriesKey: `${AppConstants.LOCAL_SOURCE_ID}_A`, title: 'A', posterUrl: '', backdropUrl: '',
          overview: '', year: 2022, rating: 8, tmdbId: 0,
          episodes: [
            makeMovie('a1', 'A1', 2022, 8, '1080P', AppConstants.LOCAL_SOURCE_ID, 'local', 10, 100),
            makeMovie('a2', 'A2', 2022, 8, '1080P', AppConstants.LOCAL_SOURCE_ID, 'local', 10, 90),
            makeMovie('a3', 'A3', 2022, 8, '1080P', AppConstants.LOCAL_SOURCE_ID, 'local', 10, 80)
          ]
        },
        {
          seriesKey: 'plex_B', title: 'B', posterUrl: '', backdropUrl: '',
          overview: '', year: 2020, rating: 9, tmdbId: 0,
          episodes: [makeMovie('b1', 'B1', 2020, 9, '4K', 'plex', 'plex', 10, 50)]
        }
      ];
      expect(LibraryCatalog.seriesSourceId(series[0])).assertEqual(AppConstants.LOCAL_SOURCE_ID);
      expect(LibraryCatalog.sortSeries(series, 'episodes')[0].seriesKey).assertEqual(series[0].seriesKey);
      expect(LibraryCatalog.filterSeries(series, AppConstants.LOCAL_SOURCE_ID, '2020').length).assertEqual(1);
      expect(LibraryCatalog.filterSeries(series, 'plex', '2010').length).assertEqual(0);
    });

    it('refreshes_plex_base_url_and_token_on_playback_resolve', 0, async () => {
      const src: MediaSource = {
        id: 's_plex',
        name: 'plex',
        type: 'plex',
        baseUrl: 'https://192.168.1.99:32400',
        rootPath: '/',
        username: '',
        password: 'new_tok',
        allowInsecureTls: true,
        cacheAlist302: false,
        createdAt: 0,
        lastScannedAt: 0
      };
      const item: MediaItem = {
        id: 'plex_1',
        sourceId: src.id,
        sourceType: 'plex',
        remotePath: '/movies/goldrush.avi',
        streamUrl: 'http://10.0.0.2:32400/library/parts/9/17000/file.avi?X-Plex-Token=old_tok',
        fileName: 'goldrush.avi',
        fileSize: 0,
        mediaType: 'movie',
        seriesKey: 'plex_1',
        seriesTitle: '淘金记',
        seasonNo: 1,
        episodeNo: 0,
        title: '淘金记',
        originalTitle: '',
        year: 1925,
        overview: '',
        posterUrl: '',
        backdropUrl: '',
        rating: 0,
        qualityTag: '',
        tmdbId: 0,
        durationMs: 0,
        subtitleUrl: 'http://10.0.0.2:32400/library/streams/12?X-Plex-Token=old_tok',
        addedAt: 0
      };
      const resolved = await RemoteSourceClient.resolvePlayableStream(item, src);
      expect(resolved.streamUrl).assertEqual('https://192.168.1.99:32400/library/parts/9/17000/file.avi?X-Plex-Token=new_tok');
      expect(resolved.subtitleUrl).assertEqual('http://10.0.0.2:32400/library/streams/12?X-Plex-Token=new_tok');
    });

    it('subtitle_precision_ascii_fingerprint_hash_and_ranking', 0, () => {
      // L3: 去重音归一化
      expect(SubtitleService.normalizeAsciiQuery('Les Misérables')).assertEqual('Les Miserables');

      // L1: OpenSubtitles 64-bit MovieHash 纯函数校验
      const head = new Uint8Array(65536);
      const tail = new Uint8Array(65536);
      head[0] = 1;
      tail[0] = 2;
      const hash = SubtitleService.computeMovieHashFromChunks(head, tail, 1048576);
      // 1048576 (0x100000) + 1 + 2 = 0x100003
      expect(hash).assertEqual('0000000000100003');

      // L4: 版本指纹提取（真实 Plex 电影文件名）
      const fp = SubtitleService.extractReleaseFingerprint('Les.Misérables.2019.1080p.BluRay.x264.AAC5.1-[YTS.MX].mp4');
      expect(fp.year).assertEqual(2019);
      expect(fp.source).assertEqual('bluray');
      expect(fp.group).assertEqual('yts');
      expect(fp.resolution).assertEqual('1080p');

      // L4: 重排 —— 哈希精准 > 同年份同压制组(版本匹配) > 同年份普通 > 错年份(2012)沉底
      const candidates: OnlineSubtitleResult[] = [
        {
          id: 'wrong_2012',
          title: 'Les.Miserables.2012.1080p.BluRay.x264.YIFY.chs.ass',
          language: 'zh',
          langLabel: '中文',
          format: 'ASS',
          downloadUrl: 'https://example.com/2012.ass',
          sourceName: 'Assrt'
        },
        {
          id: 'ok_2019_web',
          title: 'Les.Miserables.2019.1080p.WEB-DL.srt',
          language: 'zh',
          langLabel: '中文',
          format: 'SRT',
          downloadUrl: 'https://example.com/2019_web.srt',
          sourceName: 'SubDL'
        },
        {
          id: 'best_2019_yts',
          title: 'Les.Miserables.2019.1080p.BluRay.x264-[YTS.MX].zh.srt',
          language: 'zh',
          langLabel: '中文',
          format: 'SRT',
          downloadUrl: 'https://example.com/2019_yts.srt',
          sourceName: 'SubDL'
        },
        {
          id: 'hash_hit',
          title: 'Les.Miserables.2019.BluRay.srt',
          language: 'zh',
          langLabel: '中文',
          format: 'SRT',
          downloadUrl: 'osdl://download?file_id=1',
          sourceName: 'OpenSubtitles',
          matchBadge: '哈希精准'
        }
      ];
      const ranked = SubtitleService.rankSubtitleResults(
        candidates,
        'Les.Misérables.2019.1080p.BluRay.x264.AAC5.1-[YTS.MX].mp4',
        'Les Miserables',
        'all',
        2019
      );
      expect(ranked.length).assertEqual(4);
      expect(ranked[0].id).assertEqual('hash_hit');
      expect(ranked[0].matchBadge).assertEqual('哈希精准');
      expect(ranked[1].id).assertEqual('best_2019_yts');
      expect(ranked[1].matchBadge).assertEqual('版本匹配');
      expect(ranked[2].id).assertEqual('ok_2019_web');
      expect(ranked[3].id).assertEqual('wrong_2012');
    });

  });
}
