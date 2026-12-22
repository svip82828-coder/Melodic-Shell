/**
 * @name 万象音源
 * @description 万象数据API（api.vsaa.cn）音乐接口的洛雪(LX)音源脚本：按歌曲 id 取播放地址。
 * 支持 网易云/酷我/酷狗/咪咕/汽水/QQ/B站/JOOX；密钥可在 https://api.vsaa.cn 注册后替换。
 * @version 1.0.0
 * @author Melodic
 */
const { EVENT_NAMES, request, on, send } = globalThis.lx

// 万象数据API 密钥（注册 https://api.vsaa.cn 后可在控制台看到自己的 key）
const KEY = 'sk-17f49dd22886edead8f71c53391fe9cb'
const BASE = 'https://api.vsaa.cn/api/music/'

// 平台代号 → 万象接口路径
const PLATFORM = {
  wy: 'wangyi',
  kw: 'kuwo',
  kg: 'kugou',
  mg: 'migu',
  qs: 'soda',
  tx: 'qq',
  bili: 'bili',
  joox: 'joox',
}

// 平台 → 我方音质名 → 万象 API 音质名
const QMAP = {
  wangyi: {
    '128k': '128k', '192k': '320k', '320k': '320k', flac: 'flac',
    flac24bit: 'hires', hires: 'hires', master: 'hires',
    atmos: 'hires', atmos_plus: 'hires', jymaster: 'hires', sky: 'hires', jyeffect: 'hires',
  },
  kuwo: {
    '128k': '128k', '192k': '320k', '320k': '320k', flac: 'flac',
    flac24bit: 'flac', hires: 'flac', master: 'flac',
    atmos: 'flac', atmos_plus: 'flac',
  },
  kugou: {
    '128k': '128k', '192k': '320k', '320k': '320k', flac: 'flac',
    flac24bit: 'hires', hires: 'hires', master: 'hires',
    atmos: 'hires', atmos_plus: 'hires',
  },
  migu: {
    '128k': 'PQ', '192k': 'HQ', '320k': 'HQ', flac: 'SQ',
    flac24bit: 'SQ', hires: 'SQ', master: 'SQ',
    atmos: '3D60', atmos_plus: 'Z3D', jymaster: 'SQ', sky: 'Z3D', jyeffect: '3D60',
  },
  soda: {
    '128k': '128k', '192k': '320k', '320k': '320k', flac: 'flac',
    flac24bit: 'flac', hires: 'flac', master: 'flac',
    atmos: 'flac', atmos_plus: 'flac', jymaster: 'flac', sky: 'flac', jyeffect: 'flac',
  },
  qq: {
    '128k': '128k', '192k': '320k', '320k': '320k', flac: 'flac',
    flac24bit: 'flac24bit', hires: 'hires', master: 'hires',
    atmos: 'hires', atmos_plus: 'hires', jymaster: 'hires', sky: 'hires', jyeffect: 'hires',
  },
  bili: {
    '128k': '128k', '192k': '192k', '320k': '320k', flac: 'flac',
    flac24bit: 'hires', hires: 'hires', master: 'dolby',
    atmos: 'dolby', atmos_plus: 'dolby', jymaster: 'dolby', sky: 'dolby', jyeffect: 'dolby',
  },
  joox: {
    '128k': '128k', '192k': '192k', '320k': '320k', flac: 'flac',
    flac24bit: 'master', hires: 'master', master: 'master',
    atmos: 'atmos', atmos_plus: 'atmos', jymaster: 'master', sky: 'atmos', jyeffect: 'atmos',
  },
}

// 低 → 高；高档取不到就逐档降，最多试 3 档
const LADDER = ['128k', '192k', '320k', 'flac', 'flac24bit', 'hires', 'atmos', 'atmos_plus', 'master']
const ALIAS = { jymaster: 'master', sky: 'atmos_plus', jyeffect: 'atmos' }

function apiQualities(platform, quality) {
  const map = QMAP[platform] || {}
  const want = ALIAS[quality] || quality || '320k'
  let i = LADDER.indexOf(want)
  if (i < 0) i = LADDER.indexOf('320k')
  const out = []
  for (; i >= 0 && out.length < 3; i--) {
    const tier = LADDER[i]
    // 空间音频不自动往普通档降（除 atmos_plus → atmos）
    if ((tier === 'atmos' || tier === 'atmos_plus') && tier !== want &&
        !(want === 'atmos_plus' && tier === 'atmos')) continue
    const q = map[tier]
    if (q && out.indexOf(q) < 0) out.push(q)
  }
  if (!out.length) out.push(map['320k'] || '320k')
  return out
}

function getJson(url, params) {
  return new Promise(function (resolve, reject) {
    let full = url
    if (params) {
      const qs = Object.keys(params)
        .filter(function (k) { return params[k] !== undefined && params[k] !== null })
        .map(function (k) { return encodeURIComponent(k) + '=' + encodeURIComponent(params[k]) })
        .join('&')
      if (qs) full += (url.indexOf('?') >= 0 ? '&' : '?') + qs
    }
    request(full, { method: 'GET', timeout: 10000 }, function (err, res) {
      if (err) return reject(new Error('请求失败: ' + (err.message || err)))
      const code = (res && res.statusCode) || 0
      let body = res && res.body
      if (typeof body === 'string') {
        try { body = JSON.parse(body) } catch (e) {}
      }
      if (code >= 400) {
        const msg = body && (body.msg || body.error)
        return reject(new Error('HTTP ' + code + (msg ? ' · ' + msg : '')))
      }
      if (body && typeof body === 'object' && body.errcode) {
        return reject(new Error('万象: ' + (body.msg || ('errcode ' + body.errcode))))
      }
      resolve(body)
    })
  })
}

function idOf(info, source) {
  if (!info) return ''
  const pick = {
    wy: [info.songmid, info.id],
    kg: [info.hash, info.songmid, info.id],
    kw: [info.rid, info.songmid, info.id],
    mg: [info.songmid, info.copyrightId, info.id],
    bili: [info.bvid, info.songmid, info.id],
    joox: [info.songmid, info.encodeSongId, info.id],
  }[source] || [info.songmid, info.id]
  for (let i = 0; i < pick.length; i++) {
    const v = pick[i]
    if (typeof v === 'string' && v) return v.replace(/^(kw_|qq_|wy_|kg_|mg_|qs_)/, '')
    if (typeof v === 'number') return String(v)
  }
  return ''
}

function findId(platform, keyword) {
  return getJson(BASE + platform + '/index.php', {
    action: 'search', keyword: keyword, type: 'music', key: KEY,
  }).then(function (data) {
    const list = (data && data.data) || []
    const first = list[0]
    if (!first) return ''
    return String(first.id || first.bvid || first.encodeSongId || first.songmid || '')
  }).catch(function () { return '' })
}

function source(platform, id, quality) {
  return getJson(BASE + platform + '/index.php', {
    action: 'musicSource', id: id, quality: quality, key: KEY,
  })
}

// 有损容器/格式（选了无损还返回这些就当作没拿到，继续往下一档找）
const LOSSY = { mp3: 1, m4a: 1, aac: 1, ogg: 1, mflac: 1, mgg: 1 }
const MFLAC = { mflac: 1, mgg: 1 }

function formatOf(r) {
  if (!r) return ''
  let f = String(r.type || r.format || r.ext || r.quality || '').toLowerCase()
  if (!f && r.url) {
    const m = String(r.url).split('?')[0].match(/\.([a-z0-9]+)$/i)
    if (m) f = m[1].toLowerCase()
  }
  return f
}

function resolve(sourceKey, musicInfo, quality) {
  const platform = PLATFORM[sourceKey]
  if (!platform) return Promise.reject(new Error('不支持的平台: ' + sourceKey))
  const want = ALIAS[quality] || quality || '320k'
  const lossless = LADDER.indexOf(want) >= LADDER.indexOf('flac')
  const qs = apiQualities(platform, quality)
  const id = idOf(musicInfo, sourceKey)
  const title = String((musicInfo && (musicInfo.title || musicInfo.name)) || '').trim()
  const artist = String((musicInfo && (musicInfo.artist || musicInfo.singer)) || '').trim()

  function tryId(idv) {
    let lastErr = null
    let fallbackUrl = ''
    let i = 0
    function next() {
      if (i >= qs.length) {
        if (fallbackUrl) return Promise.resolve(fallbackUrl)
        return Promise.reject(lastErr || new Error('万象未取到可用链接'))
      }
      const q = qs[i++]
      return source(platform, idv, q).then(function (data) {
        const url = data && data.url
        if (!url || !/^https?:\/\//i.test(url)) {
          const em = data && (data.error || data.msg)
          if (em) lastErr = new Error('万象: ' + em)
          return next()
        }
        const fmt = formatOf(data)
        // 加密容器播不了：先记着地址，继续看有没有能直连的
        if (MFLAC[fmt]) return next()
        // 要无损却给了有损：先留着这份降级地址，继续往下一档找
        if (lossless && LOSSY[fmt]) {
          if (!fallbackUrl) fallbackUrl = url
          return next()
        }
        return url
      }, function (e) {
        lastErr = e
        return next()
      })
    }
    return next()
  }

  function searchThenTry(err) {
    const kw = [title, artist].filter(Boolean).join(' ').trim()
    if (!kw) throw err
    return findId(platform, kw).then(function (sid) {
      if (!sid) throw err
      return tryId(sid)
    })
  }

  if (id) {
    // 有的平台 id 语义与万象要求的不一致（如咪咕的 copyrightId）：先按给的 id 试，
    // 失败再按「歌名 歌手」搜一次换万象自己的 id 重试。
    return tryId(id).then(function (u) { return u }, searchThenTry)
  }
  const kw = [title, artist].filter(Boolean).join(' ').trim()
  if (!kw) return Promise.reject(new Error('缺少歌曲 id 和歌名'))
  return findId(platform, kw).then(function (sid) {
    if (!sid) throw new Error('搜不到这首歌: ' + kw)
    return tryId(sid)
  })
}

// 简单结果缓存（20 分钟）
const cache = {}
function cachedResolve(sourceKey, info, quality) {
  const ck = sourceKey + '|' + idOf(info, sourceKey) + '|' + (info && (info.title || info.name) || '') + '|' + quality
  const hit = cache[ck]
  if (hit && Date.now() - hit.at < 20 * 60 * 1000) return Promise.resolve(hit.url)
  return resolve(sourceKey, info, quality).then(function (url) {
    cache[ck] = { url: url, at: Date.now() }
    return url
  })
}

const sources = {
  wy: { name: '网易云 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'flac24bit', 'hires'] },
  kw: { name: '酷我 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
  kg: { name: '酷狗 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'flac24bit', 'hires'] },
  mg: { name: '咪咕 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'atmos', 'atmos_plus'] },
  qs: { name: '汽水 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
  tx: { name: 'QQ · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'flac24bit', 'hires'] },
  bili: { name: 'B站 · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'hires', 'atmos'] },
  joox: { name: 'JOOX · 万象', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac', 'atmos', 'master'] },
}

on(EVENT_NAMES.request, function (payload) {
  if (!payload || payload.action !== 'musicUrl') {
    return Promise.reject(new Error('只支持 musicUrl'))
  }
  const info = payload.info || {}
  if (!info.musicInfo) return Promise.reject(new Error('缺少 musicInfo'))
  return cachedResolve(payload.source, info.musicInfo, info.type || '320k')
})

send(EVENT_NAMES.inited, { openDevTools: false, sources: sources })
