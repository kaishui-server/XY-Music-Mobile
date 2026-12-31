"use strict";

// SPDX-License-Identifier: AGPL-3.0-only
// 由兼容 MusicFree 的宿主提供 axios 和可选的用户变量。

const axios = require("axios");

const API = "https://api.bilibili.com";
const UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/121 Safari/537.36";
const PAGE_SIZE = 30;
const ORIGINAL_AUDIO = "bilibili_original_audio";
const HTTP_HEADERS = {
  "user-agent": UA,
  accept: "application/json, text/plain, */*",
  "accept-language": "zh-CN,zh;q=0.9,en;q=0.8",
};
const SEARCH_HEADERS = {
  ...HTTP_HEADERS,
  origin: "https://search.bilibili.com",
  referer: "https://search.bilibili.com/",
};

function imageUrl(value) {
  if (!value) return "";
  return String(value).startsWith("//") ? `https:${value}` : String(value);
}

function stripHtml(value) {
  return String(value || "")
    .replace(/<em class="keyword">/gi, "")
    .replace(/<\/em>/gi, "")
    .replace(/<[^>]+>/g, "")
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'");
}

function seconds(value) {
  if (typeof value === "number") return value;
  if (typeof value !== "string") return 0;
  return value.split(":").reduce((total, part) => total * 60 + Number(part || 0), 0);
}

function pageNumber(page) {
  const value = Number(page);
  return Number.isFinite(value) && value > 0 ? Math.floor(value) : 1;
}

function accountCookie() {
  const variables = typeof env !== "undefined" && typeof env.getUserVariables === "function"
    ? env.getUserVariables() || {}
    : {};
  const cookie = String(variables.cookie || "").trim().replace(/^cookie:\s*/i, "");
  if (cookie && /^[\x20-\x7e]+$/.test(cookie) && /^[\w.-]+=/.test(cookie)) return cookie;

  const session = String(variables.sessdata || "").trim().replace(/^SESSDATA=/i, "");
  return /^[\x21-\x3a\x3c-\x5b\x5d-\x7e]+$/.test(session)
    ? `SESSDATA=${session}`
    : "";
}

const QUICK_LOOKUPS = new Set([
  "/x/web-interface/search/type", "/x/web-interface/view", "/x/player/playurl",
]);

function publicSession() {
  return { cookie: accountCookie(), canUsePublic: true };
}

async function request(path, options = {}, session = publicSession()) {
  async function fetchData(cookie) {
    const timeout = options.timeout || 15000;
    const response = await axios.get(`${API}${path}`, {
      ...options,
      timeout: cookie && QUICK_LOOKUPS.has(path) ? Math.min(timeout, 3000) : timeout,
      ...(cookie ? { headers: { ...options.headers, cookie }, maxRedirects: 0 } : {}),
    });
    const body = response.data;
    if (!body || body.code !== 0) {
      const error = new Error(body && body.message ? body.message : `Bilibili request failed: ${path}`);
      error.code = body && body.code;
      error.response = response;
      throw error;
    }
    return body.data;
  }

  try {
    return await fetchData(session.cookie);
  } catch (error) {
    const response = error.response;
    const status = response && response.status;
    const retryAfter = response && response.headers && response.headers["retry-after"] != null;
    const invalidSession = status === 401 || Number(error.code) === -101;
    // XY Music 的 XHR 桥按 JSON code 暴露宿主生成的网络错误。
    const networkFailure = status === 599 || Number(error.code) === 599 ||
      error.code === "ECONNABORTED" || error.code === "ETIMEDOUT";
    if (!session.cookie || !session.canUsePublic || retryAfter || !(invalidSession || networkFailure)) {
      throw error;
    }
    session.cookie = "";
    return fetchData("");
  }
}

function media(result) {
  const title = stripHtml(result.title);
  return {
    id: result.cid || result.bvid || result.aid,
    aid: result.aid,
    bvid: result.bvid,
    cid: result.cid,
    title,
    alias: (title.match(/《(.+?)》/) || [])[1],
    artist: result.author || (result.owner && result.owner.name) || "",
    mid: result.mid || (result.owner && result.owner.mid),
    album: result.bvid || result.aid,
    artwork: imageUrl(result.pic),
    duration: seconds(result.duration),
    quality: ORIGINAL_AUDIO,
    qualityLabel: "视频原声",
    qualities: [ORIGINAL_AUDIO],
    pubdate: Number(result.pubdate || result.created) || undefined,
    date: result.pubdate || result.created ? new Date(Number(result.pubdate || result.created) * 1000).toISOString().slice(0, 10) : "",
    description: result.description || result.desc || "",
    tags: typeof result.tag === "string" ? result.tag.split(",").filter(Boolean) : [],
  };
}

async function searchBase(keyword, page, searchType) {
  const session = publicSession();
  const options = {
    timeout: 8000,
    params: {
      keyword,
      page: pageNumber(page),
      page_size: PAGE_SIZE,
      search_type: searchType,
    },
    headers: SEARCH_HEADERS,
  };
  for (let attempt = 0; ; attempt++) {
    try {
      const result = await request("/x/web-interface/search/type", options, session);
      if (searchType === "bili_user" &&
          (!result || typeof result !== "object" || Array.isArray(result) ||
            (result.result != null && !Array.isArray(result.result)))) {
        throw new Error("B 站返回了无效的 UP 主搜索结果");
      }
      return result;
    } catch (error) {
      const status = error.response && error.response.status;
      const headers = error.response && error.response.headers;
      const code = Number(error.code);
      const restricted = status === 412 || status === 429 || code === -412 ||
        /request was banned/i.test(error.message || "");
      // 登录/权限错误和服务端明确要求等待时，不继续发送请求。
      const retryLater = headers && headers["retry-after"] != null;
      if (attempt === 2 || status === 401 || status === 403 ||
          code === -101 || code === -403 || retryLater) {
        if (restricted) throw new Error("搜索暂时失败。");
        throw error;
      }
      await new Promise((resolve) => setTimeout(resolve, attempt === 0 ? 400 : 900));
    }
  }
}

async function searchVideos(keyword, page) {
  const text = String(keyword || "").trim();
  const isVideoAddress = /^(?:BV[a-zA-Z0-9]{10}|av[1-9]\d*)$/i.test(text) ||
    /^https?:\/\/(?:www\.)?bilibili\.com\/video\//i.test(text);
  if (isVideoAddress) {
    const item = pageNumber(page) === 1 ? await importMusicItem(text) : undefined;
    return { isEnd: true, data: item ? [item] : [] };
  }
  const result = await searchBase(keyword, page, "video");
  return { isEnd: Number(result.numResults || 0) <= pageNumber(page) * PAGE_SIZE, data: (result.result || []).map(media) };
}

async function searchArtists(keyword, page) {
  const result = await searchBase(keyword, page, "bili_user");
  return {
    isEnd: Number(result.numResults || 0) <= pageNumber(page) * PAGE_SIZE,
    data: (result.result || []).filter((item) => item && item.mid && item.uname).map((item) => ({
      id: item.mid,
      mid: item.mid,
      uid: item.mid,
      userId: item.mid,
      name: item.uname,
      avatar: imageUrl(item.upic),
      description: item.usign || "",
      fans: item.fans,
      worksNum: item.videos,
      platform: "bilibili",
    })),
  };
}

async function getVideoView(item, session) {
  const params = item.bvid ? { bvid: item.bvid } : { aid: item.aid || item.id };
  return request("/x/web-interface/view", { params, headers: HTTP_HEADERS }, session);
}

async function artistMid(artistItem) {
  const mid = [artistItem.mid, artistItem.uid, artistItem.userId, artistItem.id]
    .map((id) => String(id || "").trim())
    .find((id) => /^[1-9]\d{0,15}$/.test(id));
  if (mid) return mid;
  const video = artistItem.bilibiliVideo;
  if (video) {
    const bvid = [video.bvid, video.id].find((id) => /^BV[0-9A-Za-z]{10}$/.test(String(id || "")));
    const aid = [video.aid, video.id].find((id) => /^[1-9]\d*$/.test(String(id || "")));
    if (bvid || aid) {
      const detail = await getVideoView({ bvid, aid });
      if (detail.owner && detail.owner.mid) return String(detail.owner.mid);
    }
  }
  throw new Error("无法确认该 UP 主的 B 站 UID");
}

function spaceHeaders(mid) {
  return { ...HTTP_HEADERS, referer: `https://space.bilibili.com/${mid}/` };
}

async function getArtistInfo(artistItem) {
  const mid = await artistMid(artistItem);
  // 头像与粉丝数由宿主直接读取，插件只交付其余作者资料。
  const profile = await request("/x/web-interface/card", {
    params: { mid },
    headers: spaceHeaders(mid),
  });
  if (!profile || !profile.card) throw new Error("B 站未返回作者资料");
  return {
    id: mid,
    mid,
    name: profile.card.name || artistItem.name || "",
    description: profile.card.sign || "",
    worksNum: profile.archive_count,
  };
}

function hasNextCollectionPage(info, page) {
  const number = Number(info && (info.page_num ?? info.num));
  const size = Number(info && (info.page_size ?? info.size));
  const total = Number(info && info.total);
  if (number !== page || !Number.isSafeInteger(size) || size <= 0 ||
      !Number.isSafeInteger(total) || total < 0) {
    throw new Error("B 站返回了无效的合集分页信息");
  }
  return page * size < total;
}

async function getArtistCollections(artistItem) {
  const mid = await artistMid(artistItem);
  const collections = new Map();
  const session = publicSession();
  for (let page = 1; ; page++) {
    const data = await request("/x/polymer/web-space/seasons_series_list", {
      params: { mid, page_num: page, page_size: 20 },
      headers: spaceHeaders(mid),
    }, session);
    session.canUsePublic = false;
    const items = data && data.items_lists;
    if (!items) throw new Error("B 站返回了无效的合集列表");
    for (const [key, type, isSeries] of [
      ["seasons_list", "season_id", false], ["series_list", "series_id", true],
    ]) {
      for (const entry of items[key] || []) {
        const meta = entry && entry.meta;
        if (!meta || !meta[type]) continue;
        const id = String(meta[type]);
        collections.set(key + "/" + id, {
          id,
          isSeries,
          title: meta.title || meta.name || (isSeries ? "系列" : "合集"),
          artwork: imageUrl(meta.cover),
          description: meta.description || "",
          count: meta.total,
        });
      }
    }
    if (!hasNextCollectionPage(items.page, page)) return { data: [...collections.values()] };
  }
}

async function getCollectionWorks(artistItem, collection) {
  const mid = await artistMid(artistItem);
  const songs = new Map();
  const session = publicSession();
  for (let page = 1; ; page++) {
    const data = await request(collection.isSeries
      ? "/x/series/archives" : "/x/polymer/web-space/seasons_archives_list", {
      params: collection.isSeries
        ? { mid, series_id: collection.id, pn: page, ps: 50 }
        : { mid, season_id: collection.id, page_num: page, page_size: 50 },
      headers: spaceHeaders(mid),
    }, session);
    session.canUsePublic = false;
    if (!data || !Array.isArray(data.archives)) throw new Error("B 站返回了无效的合集作品");
    for (const row of data.archives) {
      if (!row || !(row.bvid || row.aid) || typeof row.title !== "string") continue;
      const id = String(row.aid || row.bvid);
      songs.set(id, {
        ...media({ ...row, author: artistItem.name || artistItem.title, mid, pubdate: row.pubdate || row.ctime }),
        album: collection.title,
      });
    }
    if (!hasNextCollectionPage(data.page, page)) return { data: [...songs.values()] };
  }
}

async function getArtistWorks(artistItem, page, type) {
  if (type === "album" || pageNumber(page) > 1) return { isEnd: true, data: [] };
  const mid = await artistMid(artistItem);

  // 个人空间「播放全部」按稿件 ID 续页，分页边界可能重复一个稿件。
  const seen = new Set();
  const musicPosts = [];
  const otherPosts = [];
  const musicTids = new Set([3, 28, 29, 30, 31, 59, 130, 193, 243]);
  const cursors = new Set();
  let cursor = {};
  let total;
  const session = publicSession();
  for (;;) {
    const data = await request("/x/v2/medialist/resource/list", {
      params: { type: 1, biz_id: mid, ps: 50, direction: "false", ...cursor },
      headers: HTTP_HEADERS,
    }, session);
    session.canUsePublic = false;
    const count = data && data.total_count != null ? Number(data.total_count) : NaN;
    const more = data && data.has_more;
    const rows = data && data.media_list;
    if (!Number.isSafeInteger(count) || count < 0 || typeof more !== "boolean" ||
        (!Array.isArray(rows) && !(rows == null && count === 0 && !more))) {
      throw new Error("B 站主页投稿返回了无效分页数据");
    }
    if (total === undefined) total = count;
    for (const row of rows || []) {
      if (!row || !row.id || !row.type || typeof row.title !== "string") {
        throw new Error("B 站投稿缺少编号或标题");
      }
      const aid = String(row.id);
      cursor = { oid: aid, otype: String(row.type) };
      if (seen.has(aid)) continue;
      seen.add(aid);
      const post = media({
        aid,
        bvid: row.bv_id,
        title: row.title,
        author: (row.upper && row.upper.name) || artistItem.name,
        mid: (row.upper && row.upper.mid) || mid,
        pic: row.cover,
        duration: row.duration,
        pubdate: row.pubtime,
        description: row.intro,
      });
      (musicTids.has(Number(row.tid)) ? musicPosts : otherPosts).push(post);
    }
    const cursorKey = cursor.oid + "/" + cursor.otype;
    const stalled = !cursor.oid || cursors.has(cursorKey);
    if (more && !stalled) {
      cursors.add(cursorKey);
      continue;
    }
    const expected = Math.max(total, count);
    let complete = !more && seen.size >= expected;
    if (!complete && !more && seen.size) {
      try {
        const stats = await request("/x/space/navnum", {
          params: { mid },
          headers: { ...HTTP_HEADERS, referer: `https://space.bilibili.com/${mid}/` },
        }, session);
        complete = Number(stats && stats.video) === seen.size;
      } catch (_) {
        // 无法独立核对时保留分页错误。
      }
    }
    if (complete || (stalled && seen.size >= expected)) {
      return { isEnd: true, data: musicPosts.concat(otherPosts) };
    }
    throw new Error("B 站投稿分页中断，已核对 " + seen.size + "/" + expected + " 条");
  }
}

async function getMediaSource(item) {
  const session = publicSession();
  let cid = item.cid;
  if (!cid) {
    const view = await getVideoView(item, session);
    cid = view.cid || (view.pages && view.pages[0] && view.pages[0].cid);
  }
  const params = { ...(item.bvid ? { bvid: item.bvid } : { aid: item.aid || item.id }), cid, fnval: 16, fnver: 0, fourk: 1 };
  const data = await request("/x/player/playurl", { params, headers: HTTP_HEADERS }, session);
  const audios = data.dash && Array.isArray(data.dash.audio) ? data.dash.audio : [];
  const selected = [...audios].sort((a, b) => b.bandwidth - a.bandwidth)
    .find(audio => audio.baseUrl || audio.base_url);
  const url = selected && (selected.baseUrl || selected.base_url);
  if (!url) throw new Error("Bilibili audio stream unavailable");
  return {
    url,
    quality: ORIGINAL_AUDIO,
    qualityLabel: "视频原声",
    headers: { "user-agent": UA, referer: `https://www.bilibili.com/video/${item.bvid || `av${item.aid || item.id}`}` },
  };
}

async function getMvSource(item, quality) {
  const session = publicSession();
  const detail = item.cid ? item : await getVideoView(item, session);
  const cid = detail.cid || (detail.pages && detail.pages[0] && detail.pages[0].cid);
  if (!cid) throw new Error("B 站视频缺少 CID");
  const bvid = detail.bvid || item.bvid;
  const aid = detail.aid || item.aid || item.id;
  const qn = { "1080P": 80, "720P": 64, "480P": 32, "360P": 16 }[quality] || 64;
  const data = await request("/x/player/playurl", {
    headers: HTTP_HEADERS,
    params: { ...(bvid ? { bvid } : { aid }), cid, qn, fnval: 1 },
  }, session);
  const segments = data.durl || [];
  if (segments.length !== 1 || !segments[0].url) {
    throw new Error("B 站未返回可直接播放的单段视频");
  }
  const labels = { 80: "1080P", 64: "720P", 32: "480P", 16: "360P" };
  return {
    url: segments[0].url,
    backupUrls: segments[0].backup_url || [],
    selectedQuality: labels[data.quality],
    availableQualities: (data.accept_quality || []).map(id => labels[id]).filter(Boolean),
    headers: { "User-Agent": UA, Referer: `https://www.bilibili.com/video/${bvid || "av" + aid}/` },
  };
}

async function getMusicInfo(item) {
  const detail = await getVideoView(item);
  return media(detail);
}

async function getAlbumInfo(item) {
  const detail = await getVideoView(item);
  const pages = detail.pages || [];
  const list = pages.length ? pages.map((part) => ({ ...media(detail), id: part.cid, cid: part.cid, title: part.part || detail.title, duration: seconds(part.duration) })) : [media(detail)];
  return { isEnd: true, musicList: list, albumItem: { ...item, title: detail.title, artwork: imageUrl(detail.pic), description: detail.desc || "" } };
}

async function importMusicItem(urlLike) {
  const text = String(urlLike || "");
  const bvid = (text.match(/\bBV[a-zA-Z0-9]{10}\b/) || [])[0];
  const aid = (text.match(/(?:av|aid[=/])([0-9]+)/i) || [])[1] || (/^\d+$/.test(text.trim()) ? text.trim() : "");
  if (!bvid && !aid) return undefined;
  return getMusicInfo({ id: bvid || aid, bvid, aid });
}

async function recognizedMusic(item) {
  if (item.bilibiliRecognizedSong) return item.bilibiliRecognizedSong;
  const identity = item.bvid ? { bvid: item.bvid } : { aid: item.aid || item.id };
  const detail = item.cid ? item : await getVideoView(item);
  const part = Array.isArray(detail.pages) && detail.pages[Number(item.page || 1) - 1];
  const cid = item.cid || (part && part.cid) || detail.cid;
  if (!cid) return null;

  const tags = await request("/x/web-interface/view/detail/tag", {
    params: { ...identity, cid },
    headers: HTTP_HEADERS,
  });
  const tag = Array.isArray(tags) && tags.find(row =>
    row && row.tag_type === "bgm" && /^MA\d+$/.test(row.music_id),
  );
  if (!tag) return null;
  const music = await request("/x/copyright-music-publicity/bgm/detail", {
    params: { music_id: tag.music_id },
    headers: HTTP_HEADERS,
  });
  return music && {
    title: music.music_title,
    artist: music.origin_artist || music.origin_artist_list ||
      (Array.isArray(music.artists) ? music.artists.map(artist => artist && artist.name).filter(Boolean).join("、") : ""),
  };
}

function lyricMatchKey(value) {
  return String(value || "").normalize("NFKC").toLowerCase()
    .replace(/[\s·・.'’\-_,，、]+/g, "");
}

// 网易云公开歌词接口参考开源 MusicFree 网易云插件的原文/翻译轨处理，
// 搜索与歌词端点见 MoTeam-cn/Music-Api 的网易云接口文档。
const NETEASE = "https://music.163.com";
const NETEASE_LYRICS_HEADERS = {
  "user-agent": UA,
  accept: "application/json",
  referer: NETEASE + "/",
};

function matchesLyricArtist(track, wanted) {
  const artists = Array.isArray(track.artists) ? track.artists : track.ar;
  if (!Array.isArray(artists) || !artists.length) return false;
  if (artists.length === 1) {
    const artist = artists[0] || {};
    return [artist.name, ...(Array.isArray(artist.alias) ? artist.alias : [])].some(name => lyricMatchKey(name) === wanted);
  }
  return lyricMatchKey(artists.map(artist => artist && artist.name).join("、")) === wanted;
}

async function getLyrics(item) {
  if (!item || typeof item !== "object") return { lyric: "" };
  try {
    const song = await recognizedMusic(item);
    const title = lyricMatchKey(song && song.title);
    const artist = lyricMatchKey(song && song.artist);
    if (!title || !artist) return { lyric: "" };
    const request = (path, params) => axios.get(NETEASE + path, {
      params,
      headers: NETEASE_LYRICS_HEADERS,
      timeout: 5000,
    });
    const search = await request("/api/search/get/web", {
      s: `${song.title} ${song.artist}`, type: 1, limit: 12, offset: 0,
    });
    const rows = search.data && search.data.result && search.data.result.songs;
    const durationMs = Number(item.durationMs) > 0 ? Number(item.durationMs) : seconds(item.duration) * 1000;
    const distance = row => Math.abs(Number(row.duration || row.dt || 0) - durationMs);
    const matches = [];
    const seen = new Set();
    for (const row of Array.isArray(rows) ? rows : []) {
      if (!row || !/^\d+$/.test(String(row.id)) || seen.has(String(row.id)) ||
          lyricMatchKey(row.name) !== title || !matchesLyricArtist(row, artist) ||
          (durationMs > 0 && (!Number(row.duration || row.dt) ||
            distance(row) > Math.max(8000, durationMs * 0.05)))) {
        continue;
      }
      seen.add(String(row.id));
      matches.push(row);
    }
    if (durationMs > 0) matches.sort((left, right) => distance(left) - distance(right));
    // 时长缺失时只采用唯一命中的录音，避免把现场版歌词配给原版。
    if (durationMs <= 0 && matches.length !== 1) return { lyric: "" };

    const timed = /\[\d{1,3}:\d{2}/;
    let plain = null;
    for (const match of matches.slice(0, 2)) {
      try {
        const { data } = await request("/api/song/lyric", {
          id: String(match.id), lv: -1, tv: -1,
        });
        const rawLrc = data && data.lrc && data.lrc.lyric;
        if (typeof rawLrc !== "string" || !timed.test(rawLrc)) continue;
        const translation = data.tlyric && data.tlyric.lyric;
        if (typeof translation === "string" && timed.test(translation) &&
            translation.trim() !== rawLrc.trim()) {
          return { rawLrc, translation };
        }
        if (!plain) plain = { rawLrc };
      } catch (_) {
        // 单个录音无歌词或接口超时，继续检查下一个同版候选。
      }
    }
    return plain || { lyric: "" };
  } catch (_) {
    return { lyric: "" };
  }
}

function favoriteFolderId(input) {
  const text = String(input || "").trim();
  if (/^[1-9]\d*$/.test(text)) return text;
  // 网页空间收藏夹 URL 的 fid 是完整的 media_id。
  const url = text.match(/https?:\/\/(?:[a-z0-9-]+\.)*bilibili\.com(?=\/)([^\s"'<>]+)/i);
  if (!url) return "";
  return (url[1].match(/[?&]fid=([1-9]\d*)(?=[&#]|$)/i) ||
    url[1].match(/\/(?:list\/ml|playlist\/pl)([1-9]\d*)(?=[/?#]|$)/i) || [])[1] || "";
}

async function importMusicSheet(input) {
  const id = favoriteFolderId(input);
  if (!id) throw new Error("请输入 B 站收藏夹ID");

  const songs = [];
  const seenVideos = new Set();
  const seenPages = new Set();
  let info;
  const session = { cookie: accountCookie(), canUsePublic: false };
  for (let page = 1; page <= 1000; page++) {
    let data;
    try {
      data = await request("/x/v3/fav/resource/list", {
        params: { media_id: id, pn: page, ps: 20, platform: "web" },
        headers: { ...HTTP_HEADERS, referer: "https://www.bilibili.com/" },
      }, session);
    } catch (error) {
      throw new Error(`B 站收藏夹第 ${page} 页读取失败，请确认收藏夹ID和访问权限（${error.message}）`);
    }
    if (!data || typeof data.has_more !== "boolean" ||
        (!Array.isArray(data.medias) && (data.medias != null || data.has_more))) {
      throw new Error("B 站返回的收藏夹数据无效");
    }
    info = info || data.info;
    const items = data.medias || [];
    const pageKey = items.map(item => `${item.type}:${item.id || item.bvid}`).join(",");
    if (data.has_more && (!pageKey || seenPages.has(pageKey))) {
      throw new Error("B 站收藏夹分页中断，请重试");
    }
    seenPages.add(pageKey);
    for (const item of items) {
      if (Number(item.type) !== 2 || (Number(item.attr) & 1) !== 0) continue;
      const aid = item.id;
      const bvid = item.bvid || item.bv_id;
      const key = String(aid || bvid || "");
      if (!key || !item.title || seenVideos.has(key)) continue;
      seenVideos.add(key);
      songs.push(media({
        aid,
        bvid,
        title: item.title,
        owner: item.upper,
        pic: item.cover,
        duration: item.duration,
        pubdate: item.pubtime || item.ctime,
      }));
    }
    if (!data.has_more) {
      if (!songs.length) throw new Error("该收藏夹没有可导入的视频歌曲");
      return {
        id,
        title: (info && info.title) || `B 站收藏夹 ${id}`,
        artwork: imageUrl(info && info.cover),
        musicList: songs,
      };
    }
  }
  throw new Error("B 站收藏夹分页未完成，请重试");
}

module.exports = {
  id: "bilibili-home-complete",
  platform: "哔哩哔哩Pro",
  appVersion: ">=0.0",
  version: "1.0.20",
  author: "XYMusic-Firefox",
  remark: "更强的哔哩哔哩插件，支持获取作者完整作品、合集、系列、视频，支持导入收藏夹。音乐交流群656117919",
  cacheControl: "no-cache",
  userVariables: [
    { key: "cookie", name: "B 站 Cookie", hint: "选填自己账号的完整 Cookie，用于搜索、作品、播放和收藏夹，优先于 SESSDATA。" },
    { key: "sessdata", name: "B 站 SESSDATA", hint: "可填写自己账号的 SESSDATA，作为 Cookie 的简化配置。" },
  ],
  primaryKey: ["id", "aid", "bvid", "cid"],
  srcUrl: "https://raw.githubusercontent.com/kaishui-server/Bilibili-Pro/main/index.js",
  hints: {
    getArtistWorks: ["作者页按 UID 读取 B 站个人空间投稿列表。"],
    importMusicItem: ["支持 B 站视频链接、BV 号、av 号或纯数字 aid。"],
    importMusicSheet: ["收藏夹ID（链接中 fid= 后的数字）"],
  },
  supportedSearchType: ["music", "album", "artist"],
  search: async (keyword, page, type) => (type === "artist" || type === "user") ? searchArtists(keyword, page) : searchVideos(keyword, page),
  getArtistInfo,
  getArtistWorks,
  getArtistCollections,
  getCollectionWorks,
  getMediaSource,
  getMvSource,
  getMusicInfo,
  getLyrics,
  getAlbumInfo,
  importMusicItem,
  importMusicSheet,
};
