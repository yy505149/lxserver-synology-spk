#!/usr/bin/env node
// 注册或刷新默认源在 sources.json 中的元数据条目。
// 用法: node register-source.js <sources.json 路径> <源脚本路径> <源 id> <源名称>
// 元数据字段解析规则与 lxserver extractMetadata 一致：读取源文件头部注释。

const fs = require('fs')

const [metaPath, scriptPath, id, name] = process.argv.slice(2)
if (!metaPath || !id || !name) {
  console.error('用法: register-source.js <metaPath> <scriptPath> <id> <name>')
  process.exit(1)
}

let original = null
let list = []
try {
  if (fs.existsSync(metaPath)) {
    original = fs.readFileSync(metaPath, 'utf8')
    const parsed = JSON.parse(original)
    if (Array.isArray(parsed)) list = parsed
  }
} catch {
  // 文件损坏或非数组时按空列表重建
}

let entry = list.find((i) => i && i.id === id)
if (!entry) {
  list.push({ id, name, enabled: true, allowUnsafeVM: true })
} else {
  // 源文件头部元信息与 lxserver extractMetadata 同规则，刷新已有条目
  let header = null
  try {
    if (scriptPath && fs.existsSync(scriptPath)) header = fs.readFileSync(scriptPath, 'utf8')
  } catch {}
  const commentMatch = header && header.match(/\/\*[*!]([\s\S]*?)\*\//)
  if (commentMatch) {
    const comment = commentMatch[1]
    const pick = (re) => {
      const m = comment.match(re)
      return m ? m[1].trim() : null
    }
    const fields = {
      version: pick(/@version\s+(.+)/),
      author: pick(/@author\s+(.+)/),
      description: pick(/@description\s+(.+)/),
      homepage: pick(/@(?:repository|homepage)\s+(.+)/),
    }
    for (const key of Object.keys(fields)) {
      if (fields[key] !== null) entry[key] = fields[key]
    }
  }
}

const next = JSON.stringify(list, null, 2)
if (original !== next) fs.writeFileSync(metaPath, next)
