"use strict";

// MusicFree plugin for Bilibili.
// It uses Bilibili's public web APIs and does not require a server or login.
// The plugin deliberately returns the original Bilibili media URL and the
// Referer header required by Bilibili's CDN.

const axios = require("axios");
const CryptoJS = require("crypto-js");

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

let anonymousCookie;
let wbiKeys;
let wbiKeysAt = 0;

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

async function request(path, options = {}) {
  const response = await axios.get(`${API}${path}`, {
    timeout: 15000,
    ...options,
  });
  const body = response.data;
  if (!body || body.code !== 0) {
    throw new Error(body && body.message ? body.message : `Bilibili request failed: ${path}`);
  }
  return body.data;
}

async function getAnonymousCookie() {
  if (anonymousCookie) return anonymousCookie;
  const data = await request("/x/frontend/finger/spi", { headers: HTTP_HEADERS });
  anonymousCookie = `buvid3=${data.b_3};buvid4=${data.b_4}`;
  return anonymousCookie;
}

function mixinKey(source) {
  const order = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48,
    7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21,
    56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52];
  return order.map((index) => source[index] || "").join("").slice(0, 32);
}

async function getWbiKeys() {
  if (wbiKeys && Date.now() - wbiKeysAt < 12 * 60 * 60 * 1000) return wbiKeys;
  let nav;
  try {
    const ts = Math.floor(Date.now() / 1000);
    const ticket = CryptoJS.HmacSHA256(`ts${ts}`, "XgwSnGZ1p").toString(CryptoJS.enc.Hex);
    const response = await axios.post(
      `${API}/bapis/bilibili.api.ticket.v1.Ticket/GenWebTicket`,
      null,
      { params: { key_id: "ec02", hexsign: ticket, "context[ts]": ts, csrf: "" }, headers: HTTP_HEADERS, timeout: 15000 },
    );
    nav = response.data && response.data.data && response.data.data.nav;
  } catch (_) {
    // Older or restricted networks may still expose the public nav endpoint.
    const fallback = await request("/x/web-interface/nav", { headers: HTTP_HEADERS });
    nav = fallback && fallback.wbi_img;
  }
  if (nav && nav.img_url && nav.sub_url) nav = { img: nav.img_url, sub: nav.sub_url };
  if (!nav || !nav.img || !nav.sub) throw new Error("Bilibili WBI keys unavailable");
  const keyName = (url) => String(url).split("/").pop().split(".")[0];
  wbiKeys = { img: keyName(nav.img), sub: keyName(nav.sub) };
  wbiKeysAt = Date.now();
  return wbiKeys;
}

async function signedParams(params) {
  const keys = await getWbiKeys();
  const query = Object.keys(params)
    .sort()
    .map((key) => {
      let value = params[key];
      if (typeof value === "string") value = value.replace(/[!'()*]/g, "");
      return `${encodeURIComponent(key)}=${encodeURIComponent(value)}`;
    })
    .join("&");
  return { ...params, w_rid: CryptoJS.MD5(`${query}${mixinKey(keys.img + keys.sub)}`).toString() };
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
  const cookie = await getAnonymousCookie();
  const params = {
    context: "", page: pageNumber(page), order: "", page_size: PAGE_SIZE,
    keyword, duration: "", tids_1: "", tids_2: "", __refresh__: true,
    _extra: "", highlight: 1, single_column: 0, platform: "pc",
    from_source: "", search_type: searchType, dynamic_offset: 0,
  };
  return request("/x/web-interface/search/type", {
    params,
    headers: { ...SEARCH_HEADERS, cookie },
  });
}

async function searchVideos(keyword, page) {
  const result = await searchBase(keyword, page, "video");
  return { isEnd: Number(result.numResults || 0) <= pageNumber(page) * PAGE_SIZE, data: (result.result || []).map(media) };
}

async function searchArtists(keyword, page) {
  const result = await searchBase(keyword, page, "bili_user");
  return {
    isEnd: Number(result.numResults || 0) <= pageNumber(page) * PAGE_SIZE,
    data: (result.result || []).map((item) => ({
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

async function getVideoView(item) {
  const params = item.bvid ? { bvid: item.bvid } : { aid: item.aid || item.id };
  return request("/x/web-interface/view", { params, headers: HTTP_HEADERS });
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
  for (let page = 1; ; page++) {
    const data = await request("/x/polymer/web-space/seasons_series_list", {
      params: { mid, page_num: page, page_size: 20 },
      headers: spaceHeaders(mid),
    });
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
  for (let page = 1; ; page++) {
    const data = await request(collection.isSeries
      ? "/x/series/archives" : "/x/polymer/web-space/seasons_archives_list", {
      params: collection.isSeries
        ? { mid, series_id: collection.id, pn: page, ps: 50 }
        : { mid, season_id: collection.id, page_num: page, page_size: 50 },
      headers: spaceHeaders(mid),
    });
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
  for (;;) {
    const data = await request("/x/v2/medialist/resource/list", {
      params: { type: 1, biz_id: mid, ps: 50, direction: "false", ...cursor },
      headers: HTTP_HEADERS,
    });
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
        });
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
  let cid = item.cid;
  if (!cid) {
    const view = await getVideoView(item);
    cid = view.cid || (view.pages && view.pages[0] && view.pages[0].cid);
  }
  const params = { ...(item.bvid ? { bvid: item.bvid } : { aid: item.aid || item.id }), cid, fnval: 16, fnver: 0, fourk: 1 };
  const data = await request("/x/player/playurl", { params, headers: HTTP_HEADERS });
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
  const detail = item.cid ? item : await getVideoView(item);
  const cid = detail.cid || (detail.pages && detail.pages[0] && detail.pages[0].cid);
  if (!cid) throw new Error("B 站视频缺少 CID");
  const bvid = detail.bvid || item.bvid;
  const aid = detail.aid || item.aid || item.id;
  const qn = { "1080P": 80, "720P": 64, "480P": 32, "360P": 16 }[quality] || 64;
  const data = await request("/x/player/playurl", {
    headers: HTTP_HEADERS,
    params: { ...(bvid ? { bvid } : { aid }), cid, qn, fnval: 1 },
  });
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
  if (!id) throw new Error("请输入公开 B 站收藏夹ID");

  const songs = [];
  const seenVideos = new Set();
  const seenPages = new Set();
  let info;
  for (let page = 1; page <= 1000; page++) {
    let data;
    try {
      data = await request("/x/v3/fav/resource/list", {
        params: { media_id: id, pn: page, ps: 20, platform: "web" },
        headers: { ...HTTP_HEADERS, referer: "https://www.bilibili.com/" },
      });
    } catch (error) {
      throw new Error(`B 站收藏夹第 ${page} 页读取失败，请确认收藏夹ID和公开状态（${error.message}）`);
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
  version: "1.0.10",
  author: "XYMusic-Firefox",
  remark: "更强的哔哩哔哩插件，支持获取作者完整作品、合集等更多信息。音乐交流群656117919",
  cacheControl: "no-cache",
  primaryKey: ["id", "aid", "bvid", "cid"],
  srcUrl: "",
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
  getAlbumInfo,
  importMusicItem,
  importMusicSheet,
};
