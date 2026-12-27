#include "wifi_transfer_server.h"

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sstream>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

namespace prism {

namespace {

constexpr size_t kMaxHeaderBytes = 64 * 1024;
constexpr size_t kStreamBufSize = 64 * 1024;
constexpr int64_t kMaxUploadBytes = 64LL * 1024 * 1024 * 1024; // 64 GB safety ceiling

void ConfigureClientSocket(int fd) {
    struct timeval tv;
    tv.tv_sec = 30;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

bool SendAll(int fd, const char* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
#ifdef MSG_NOSIGNAL
        ssize_t n = send(fd, data + sent, len - sent, MSG_NOSIGNAL);
#else
        ssize_t n = send(fd, data + sent, len - sent, 0);
#endif
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

std::string JsonEscape(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 16);
    for (unsigned char c : input) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

std::string ToLowerAscii(std::string s) {
    for (char& ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

std::string Trim(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n')) {
        start++;
    }
    size_t end = s.size();
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n')) {
        end--;
    }
    return s.substr(start, end - start);
}

std::string QueryParam(const std::string& query, const std::string& key) {
    size_t pos = 0;
    while (pos < query.size()) {
        size_t amp = query.find('&', pos);
        std::string pair = (amp == std::string::npos) ? query.substr(pos) : query.substr(pos, amp - pos);
        size_t eq = pair.find('=');
        if (eq != std::string::npos) {
            std::string k = pair.substr(0, eq);
            if (k == key) {
                return WifiTransferServer::UrlDecode(pair.substr(eq + 1));
            }
        }
        if (amp == std::string::npos) break;
        pos = amp + 1;
    }
    return "";
}

bool EnsureDirectoryExists(const std::string& dir) {
    if (dir.empty()) return false;
    struct stat st;
    if (stat(dir.c_str(), &st) == 0) {
        return S_ISDIR(st.st_mode);
    }
    std::string cur;
    for (size_t i = 0; i < dir.size(); ++i) {
        cur.push_back(dir[i]);
        if (dir[i] == '/' && cur.size() > 1) {
            mkdir(cur.c_str(), 0755);
        }
    }
    if (mkdir(dir.c_str(), 0755) == 0) return true;
    return errno == EEXIST && stat(dir.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

int HexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

const char kIndexHtml[] = R"HTML(<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>棱镜播放器 · Wi-Fi 传片</title>
<style>
  :root{--bg:#090B10;--card:#121621;--line:rgba(255,255,255,.09);--text:#F8FAFC;--muted:#94A3B8;--accent:#3B82F6;--ok:#22C55E;--danger:#EF4444;}
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;background:radial-gradient(ellipse at top,#141E35 0%,var(--bg) 60%);color:var(--text);min-height:100vh;padding:28px 18px 48px;}
  .wrap{max-width:760px;margin:0 auto;}
  .head{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:22px;}
  .brand{display:flex;align-items:center;gap:12px;}
  .logo{width:42px;height:42px;border-radius:12px;background:linear-gradient(135deg,#38BDF8,#3B82F6 55%,#7C3AED);display:flex;align-items:center;justify-content:center;font-weight:800;font-size:18px;box-shadow:0 8px 24px rgba(59,130,246,.35);}
  h1{font-size:21px;font-weight:700;letter-spacing:-.2px;}
  .sub{font-size:13px;color:var(--muted);margin-top:3px;}
  .pill{font-size:12px;padding:6px 12px;border-radius:999px;background:rgba(34,197,94,.14);color:#86EFAC;border:1px solid rgba(34,197,94,.28);white-space:nowrap;}
  .drop{border:2px dashed rgba(59,130,246,.45);border-radius:18px;background:rgba(18,22,33,.82);padding:42px 24px;text-align:center;cursor:pointer;transition:.18s ease;}
  .drop.over{border-color:#38BDF8;background:rgba(59,130,246,.14);transform:scale(1.01);}
  .drop-icon{font-size:38px;margin-bottom:10px;}
  .drop-title{font-size:17px;font-weight:700;margin-bottom:6px;}
  .drop-hint{font-size:13px;color:var(--muted);line-height:1.6;}
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;margin-top:16px;padding:11px 22px;border-radius:11px;border:none;background:var(--accent);color:#fff;font-size:14px;font-weight:600;cursor:pointer;}
  .btn:hover{filter:brightness(1.08);}
  .card{margin-top:20px;background:var(--card);border:1px solid var(--line);border-radius:16px;padding:18px;}
  .card-h{display:flex;align-items:center;justify-content:space-between;margin-bottom:12px;}
  .card-title{font-size:15px;font-weight:700;}
  .card-meta{font-size:12px;color:var(--muted);}
  .q-item,.f-item{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:11px 0;border-top:1px solid var(--line);}
  .q-item:first-child,.f-item:first-child{border-top:none;}
  .fname{font-size:14px;font-weight:500;word-break:break-all;}
  .fsub{font-size:12px;color:var(--muted);margin-top:3px;}
  .bar-bg{width:100%;height:6px;border-radius:99px;background:rgba(255,255,255,.08);overflow:hidden;margin-top:8px;}
  .bar{height:100%;width:0;background:linear-gradient(90deg,#38BDF8,#3B82F6);transition:width .12s linear;}
  .bar.done{background:var(--ok);}
  .bar.err{background:var(--danger);}
  .del{padding:6px 12px;border-radius:8px;border:1px solid rgba(239,68,68,.35);background:rgba(239,68,68,.1);color:#FCA5A5;font-size:12px;cursor:pointer;flex-shrink:0;}
  .empty{text-align:center;color:var(--muted);font-size:13px;padding:18px 0;}
  input[type=file]{display:none;}
</style>
</head>
<body>
<div class="wrap">
  <div class="head">
    <div class="brand">
      <div class="logo">▶</div>
      <div>
        <h1>棱镜播放器 · Wi-Fi 传片</h1>
        <div class="sub">局域网高速直传 · 支持视频、网课、无损音乐与外挂字幕</div>
      </div>
    </div>
    <div class="pill">● 已连接本机</div>
  </div>

  <div class="drop" id="drop">
    <div class="drop-icon">🎬</div>
    <div class="drop-title">拖放文件到这里，或点击选择</div>
    <div class="drop-hint">支持 MP4 / MKV / MOV / AVI / TS / FLAC / MP3 以及 SRT / ASS / SSA / VTT 同名字幕<br/>文件仅保存在你的鸿蒙设备本机，不经过任何外网服务器</div>
    <button class="btn" id="pickBtn" type="button">选择视频 / 字幕 / 音乐</button>
    <input id="fileInput" type="file" multiple/>
  </div>

  <div class="card" id="queueCard" style="display:none;">
    <div class="card-h">
      <div class="card-title">传输任务</div>
      <div class="card-meta" id="queueMeta"></div>
    </div>
    <div id="queueList"></div>
  </div>

  <div class="card">
    <div class="card-h">
      <div class="card-title">设备已接收文件</div>
      <div class="card-meta" id="filesMeta">加载中...</div>
    </div>
    <div id="fileList"></div>
  </div>
</div>
<script>
const drop=document.getElementById('drop');
const input=document.getElementById('fileInput');
const pickBtn=document.getElementById('pickBtn');
const queueCard=document.getElementById('queueCard');
const queueList=document.getElementById('queueList');
const queueMeta=document.getElementById('queueMeta');
const fileList=document.getElementById('fileList');
const filesMeta=document.getElementById('filesMeta');
const queue=[];
let uploading=false;

function fmtSize(b){
  if(b<1024)return b+' B';
  if(b<1048576)return (b/1024).toFixed(1)+' KB';
  if(b<1073741824)return (b/1048576).toFixed(1)+' MB';
  return (b/1073741824).toFixed(2)+' GB';
}
function esc(s){return String(s).replace(/[&<>"']/g,m=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m]));}

pickBtn.onclick=(e)=>{e.stopPropagation();input.click();};
drop.onclick=()=>input.click();
['dragenter','dragover'].forEach(ev=>drop.addEventListener(ev,e=>{e.preventDefault();drop.classList.add('over');}));
['dragleave','drop'].forEach(ev=>drop.addEventListener(ev,e=>{e.preventDefault();drop.classList.remove('over');}));
drop.addEventListener('drop',e=>{if(e.dataTransfer&&e.dataTransfer.files)enqueue(e.dataTransfer.files);});
input.addEventListener('change',()=>{if(input.files)enqueue(input.files);input.value='';});

function enqueue(files){
  for(const f of files){
    const id='q_'+Date.now()+'_'+Math.random().toString(36).slice(2,6);
    queue.push({id,file:f,state:'等待传输',pct:0,status:'wait'});
  }
  renderQueue();
  pump();
}

function renderQueue(){
  if(!queue.length){queueCard.style.display='none';return;}
  queueCard.style.display='block';
  const done=queue.filter(q=>q.status==='done').length;
  queueMeta.textContent=done+' / '+queue.length+' 已完成';
  queueList.innerHTML=queue.map(q=>`
    <div class="q-item"><div style="flex:1;min-width:0;">
      <div class="fname">${esc(q.file.name)}</div>
      <div class="fsub">${fmtSize(q.file.size)} · ${esc(q.state)}</div>
      <div class="bar-bg"><div class="bar ${q.status==='done'?'done':(q.status==='err'?'err':'')}" style="width:${q.pct}%"></div></div>
    </div></div>`).join('');
}

function pump(){
  if(uploading)return;
  const next=queue.find(q=>q.status==='wait');
  if(!next)return;
  uploading=true;
  next.status='run';
  next.state='正在发送...';
  renderQueue();
  const start=Date.now();
  const xhr=new XMLHttpRequest();
  xhr.open('POST','/api/upload?name='+encodeURIComponent(next.file.name),true);
  xhr.setRequestHeader('Content-Type','application/octet-stream');
  xhr.upload.onprogress=(e)=>{
    if(e.lengthComputable&&e.total>0){
      next.pct=Math.min(99,Math.round(e.loaded*100/e.total));
      const sec=Math.max(0.2,(Date.now()-start)/1000);
      const speed=e.loaded/sec;
      next.state=next.pct+'% · '+fmtSize(speed)+'/s';
      renderQueue();
    }
  };
  xhr.onload=()=>{
    uploading=false;
    if(xhr.status>=200&&xhr.status<300){
      next.pct=100;next.status='done';next.state='已传到设备，影库已自动入库';
      refreshFiles();
    }else{
      next.status='err';next.state='上传失败 ('+xhr.status+')';
    }
    renderQueue();
    pump();
  };
  xhr.onerror=()=>{
    uploading=false;next.status='err';next.state='连接中断，请保持手机亮屏并在本页';
    renderQueue();pump();
  };
  xhr.send(next.file);
}

async function refreshFiles(){
  try{
    const res=await fetch('/api/files');
    const data=await res.json();
    const list=data.files||[];
    filesMeta.textContent=list.length+' 个文件 · '+fmtSize(data.totalBytes||0);
    if(!list.length){
      fileList.innerHTML='<div class="empty">还没有传输过文件，把电脑里的视频或网课拖到上方即可</div>';
      return;
    }
    fileList.innerHTML=list.map(f=>`
      <div class="f-item">
        <div style="flex:1;min-width:0;">
          <div class="fname">${esc(f.name)}</div>
          <div class="fsub">${fmtSize(f.size)}</div>
        </div>
        <button class="del" onclick="delFile('${esc(encodeURIComponent(f.name))}')">删除</button>
      </div>`).join('');
  }catch(e){filesMeta.textContent='刷新失败';}
}

async function delFile(encName){
  await fetch('/api/files?name='+encName,{method:'DELETE'});
  refreshFiles();
}

refreshFiles();
</script>
</body>
</html>
)HTML";

} // namespace

WifiTransferServer& WifiTransferServer::Instance() {
    static WifiTransferServer instance;
    return instance;
}

WifiTransferServer::~WifiTransferServer() {
    Stop();
}

std::string WifiTransferServer::UrlDecode(const std::string& encoded) {
    std::string out;
    out.reserve(encoded.size());
    for (size_t i = 0; i < encoded.size(); ++i) {
        char c = encoded[i];
        if (c == '+') {
            out.push_back(' ');
        } else if (c == '%' && i + 2 < encoded.size()) {
            int hi = HexVal(encoded[i + 1]);
            int lo = HexVal(encoded[i + 2]);
            if (hi >= 0 && lo >= 0) {
                out.push_back(static_cast<char>((hi << 4) | lo));
                i += 2;
            } else {
                out.push_back(c);
            }
        } else {
            out.push_back(c);
        }
    }
    return out;
}

std::string WifiTransferServer::SanitizeFileName(const std::string& raw) {
    // Keep only the basename after any '/' or '\\'
    std::string base = raw;
    size_t slash = base.find_last_of("/\\");
    if (slash != std::string::npos) {
        base = base.substr(slash + 1);
    }

    std::string clean;
    clean.reserve(base.size());
    for (unsigned char c : base) {
        if (c < 0x20 || c == 0x7f) continue;
        if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
            c == '"' || c == '<' || c == '>' || c == '|') {
            clean.push_back('_');
        } else {
            clean.push_back(static_cast<char>(c));
        }
    }

    // Strip leading dots and whitespace to block hidden files and '.' / '..'
    while (!clean.empty() && (clean.front() == '.' || clean.front() == ' ')) {
        clean.erase(clean.begin());
    }
    while (!clean.empty() && clean.back() == ' ') {
        clean.pop_back();
    }

    if (clean.empty() || clean == "." || clean == "..") {
        return "";
    }
    if (clean.size() > 200) {
        size_t dot = clean.rfind('.');
        std::string ext = (dot != std::string::npos && clean.size() - dot <= 16) ? clean.substr(dot) : "";
        clean = clean.substr(0, 200 - ext.size()) + ext;
    }
    return clean;
}

int32_t WifiTransferServer::Start(const std::string& uploadDir, int32_t preferredPort) {
    if (running_.load()) {
        std::lock_guard<std::mutex> lock(stateMutex_);
        if (uploadDir_ == uploadDir) {
            return port_.load();
        }
    }
    Stop();

    if (!EnsureDirectoryExists(uploadDir)) {
        return 0;
    }

    if (preferredPort < 1024 || preferredPort > 65000) {
        preferredPort = 8088;
    }

    int boundFd = -1;
    int32_t boundPort = 0;
    for (int32_t p = preferredPort; p <= preferredPort + 20; ++p) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) continue;

        int opt = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

        struct sockaddr_in addr;
        std::memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons(static_cast<uint16_t>(p));

        if (bind(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) == 0 &&
            listen(fd, 16) == 0) {
            boundFd = fd;
            boundPort = p;
            break;
        }
        close(fd);
    }

    if (boundFd < 0) {
        return 0;
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        uploadDir_ = uploadDir;
        listenFd_ = boundFd;
        activeFile_.clear();
        lastCompletedFile_.clear();
    }
    activeReceivedBytes_.store(0);
    activeTotalBytes_.store(0);
    uploadedCount_.store(0);
    port_.store(boundPort);
    running_.store(true);
    revision_.fetch_add(1);

    acceptThread_ = std::thread(&WifiTransferServer::AcceptLoop, this);
    return boundPort;
}

void WifiTransferServer::Stop() {
    running_.store(false);
    int fdToClose = -1;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        fdToClose = listenFd_;
        listenFd_ = -1;
    }
    if (fdToClose >= 0) {
        shutdown(fdToClose, SHUT_RDWR);
        close(fdToClose);
    }
    if (acceptThread_.joinable()) {
        acceptThread_.join();
    }
    port_.store(0);
    activeReceivedBytes_.store(0);
    activeTotalBytes_.store(0);
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        activeFile_.clear();
    }
}

WifiTransferStatus WifiTransferServer::GetStatus() const {
    WifiTransferStatus st;
    st.running = running_.load();
    st.port = port_.load();
    st.revision = revision_.load();
    st.uploadedCount = uploadedCount_.load();
    st.activeReceivedBytes = activeReceivedBytes_.load();
    st.activeTotalBytes = activeTotalBytes_.load();
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        st.activeFile = activeFile_;
        st.lastCompletedFile = lastCompletedFile_;
    }
    return st;
}

void WifiTransferServer::AcceptLoop() {
    while (running_.load()) {
        int lfd = -1;
        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            lfd = listenFd_;
        }
        if (lfd < 0) break;

        struct sockaddr_in clientAddr;
        socklen_t clientLen = sizeof(clientAddr);
        int clientFd = accept(lfd, reinterpret_cast<struct sockaddr*>(&clientAddr), &clientLen);
        if (clientFd < 0) {
            if (!running_.load()) break;
            if (errno == EINTR) continue;
            break;
        }

        // Handle each client on a detached worker so browser polling never blocks uploads
        std::thread([this, clientFd]() {
            ConfigureClientSocket(clientFd);
            HandleClient(clientFd);
            close(clientFd);
        }).detach();
    }
}

void WifiTransferServer::SendResponse(int clientFd, int statusCode, const char* statusText,
                                      const char* contentType, const std::string& body) {
    std::ostringstream oss;
    oss << "HTTP/1.1 " << statusCode << " " << statusText << "\r\n"
        << "Content-Type: " << contentType << "\r\n"
        << "Content-Length: " << body.size() << "\r\n"
        << "Access-Control-Allow-Origin: *\r\n"
        << "Access-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n"
        << "Access-Control-Allow-Headers: Content-Type\r\n"
        << "Cache-Control: no-store\r\n"
        << "Connection: close\r\n\r\n";
    std::string header = oss.str();
    SendAll(clientFd, header.data(), header.size());
    if (!body.empty()) {
        SendAll(clientFd, body.data(), body.size());
    }
}

std::vector<WifiUploadedFile> WifiTransferServer::ListFilesLocked(const std::string& dir) const {
    std::vector<WifiUploadedFile> files;
    DIR* dp = opendir(dir.c_str());
    if (!dp) return files;
    struct dirent* ent = nullptr;
    while ((ent = readdir(dp)) != nullptr) {
        std::string name(ent->d_name);
        if (name.empty() || name[0] == '.') continue;
        if (name.size() > 5 && name.substr(name.size() - 5) == ".part") continue;
        std::string full = dir + "/" + name;
        struct stat st;
        if (stat(full.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) continue;
        WifiUploadedFile item;
        item.name = name;
        item.size = static_cast<int64_t>(st.st_size);
        item.modifiedMs = static_cast<int64_t>(st.st_mtime) * 1000LL;
        files.push_back(item);
    }
    closedir(dp);
    std::sort(files.begin(), files.end(), [](const WifiUploadedFile& a, const WifiUploadedFile& b) {
        return a.modifiedMs > b.modifiedMs;
    });
    return files;
}

std::string WifiTransferServer::ResolveUniqueName(const std::string& dir, const std::string& safeName) const {
    std::string candidate = dir + "/" + safeName;
    struct stat st;
    if (stat(candidate.c_str(), &st) != 0) {
        return safeName;
    }
    size_t dot = safeName.rfind('.');
    std::string stem = (dot != std::string::npos && dot > 0) ? safeName.substr(0, dot) : safeName;
    std::string ext = (dot != std::string::npos && dot > 0) ? safeName.substr(dot) : "";
    for (int i = 1; i <= 999; ++i) {
        std::string next = stem + " (" + std::to_string(i) + ")" + ext;
        std::string full = dir + "/" + next;
        if (stat(full.c_str(), &st) != 0) {
            return next;
        }
    }
    return safeName;
}

void WifiTransferServer::HandleClient(int clientFd) {
    std::string raw;
    raw.reserve(4096);
    char buf[4096];
    size_t headerEnd = std::string::npos;

    while (raw.size() < kMaxHeaderBytes) {
        ssize_t n = recv(clientFd, buf, sizeof(buf), 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return;
        }
        raw.append(buf, static_cast<size_t>(n));
        headerEnd = raw.find("\r\n\r\n");
        if (headerEnd != std::string::npos) break;
    }
    if (headerEnd == std::string::npos) {
        SendResponse(clientFd, 400, "Bad Request", "application/json; charset=utf-8", "{\"error\":\"bad request\"}");
        return;
    }

    std::string headerBlock = raw.substr(0, headerEnd);
    std::string initialBody = raw.substr(headerEnd + 4);

    size_t lineEnd = headerBlock.find("\r\n");
    std::string requestLine = (lineEnd == std::string::npos) ? headerBlock : headerBlock.substr(0, lineEnd);

    std::istringstream rl(requestLine);
    std::string method, target, version;
    rl >> method >> target >> version;

    std::string path = target;
    std::string query;
    size_t qpos = target.find('?');
    if (qpos != std::string::npos) {
        path = target.substr(0, qpos);
        query = target.substr(qpos + 1);
    }

    int64_t contentLength = -1;
    bool expectContinue = false;
    if (lineEnd != std::string::npos) {
        size_t cur = lineEnd + 2;
        while (cur < headerBlock.size()) {
            size_t next = headerBlock.find("\r\n", cur);
            std::string line = (next == std::string::npos)
                ? headerBlock.substr(cur)
                : headerBlock.substr(cur, next - cur);
            size_t colon = line.find(':');
            if (colon != std::string::npos) {
                std::string k = ToLowerAscii(Trim(line.substr(0, colon)));
                std::string v = Trim(line.substr(colon + 1));
                if (k == "content-length") {
                    contentLength = std::strtoll(v.c_str(), nullptr, 10);
                } else if (k == "expect" && ToLowerAscii(v).find("100-continue") != std::string::npos) {
                    expectContinue = true;
                }
            }
            if (next == std::string::npos) break;
            cur = next + 2;
        }
    }

    if (method == "OPTIONS") {
        SendResponse(clientFd, 204, "No Content", "text/plain", "");
        return;
    }
    if (method == "GET" && (path == "/" || path == "/index.html")) {
        ServeIndexPage(clientFd);
        return;
    }
    if (method == "GET" && path == "/api/files") {
        ServeFileList(clientFd);
        return;
    }
    if ((method == "POST" || method == "PUT") && path == "/api/upload") {
        HandleUpload(clientFd, query, contentLength, expectContinue, initialBody);
        return;
    }
    if (method == "DELETE" && path == "/api/files") {
        HandleDelete(clientFd, query);
        return;
    }

    SendResponse(clientFd, 404, "Not Found", "application/json; charset=utf-8", "{\"error\":\"not found\"}");
}

void WifiTransferServer::ServeIndexPage(int clientFd) {
    SendResponse(clientFd, 200, "OK", "text/html; charset=utf-8", kIndexHtml);
}

void WifiTransferServer::ServeFileList(int clientFd) {
    std::string dir;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        dir = uploadDir_;
    }
    auto files = ListFilesLocked(dir);
    int64_t totalBytes = 0;
    std::ostringstream oss;
    oss << "{\"files\":[";
    for (size_t i = 0; i < files.size(); ++i) {
        if (i > 0) oss << ",";
        totalBytes += files[i].size;
        oss << "{\"name\":\"" << JsonEscape(files[i].name)
            << "\",\"size\":" << files[i].size
            << ",\"modifiedMs\":" << files[i].modifiedMs << "}";
    }
    oss << "],\"totalBytes\":" << totalBytes
        << ",\"uploadCount\":" << uploadedCount_.load() << "}";
    SendResponse(clientFd, 200, "OK", "application/json; charset=utf-8", oss.str());
}

void WifiTransferServer::HandleUpload(int clientFd, const std::string& query, int64_t contentLength,
                                      bool expectContinue, const std::string& initialBody) {
    std::string rawName = QueryParam(query, "name");
    std::string safeName = SanitizeFileName(rawName);
    if (safeName.empty()) {
        SendResponse(clientFd, 400, "Bad Request", "application/json; charset=utf-8",
                     "{\"error\":\"invalid file name\"}");
        return;
    }
    if (contentLength < 0 || contentLength > kMaxUploadBytes) {
        SendResponse(clientFd, 411, "Length Required", "application/json; charset=utf-8",
                     "{\"error\":\"valid Content-Length required\"}");
        return;
    }

    std::string dir;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        dir = uploadDir_;
    }
    if (!EnsureDirectoryExists(dir)) {
        SendResponse(clientFd, 500, "Internal Server Error", "application/json; charset=utf-8",
                     "{\"error\":\"storage directory unavailable\"}");
        return;
    }

    if (expectContinue) {
        const char cont[] = "HTTP/1.1 100 Continue\r\n\r\n";
        SendAll(clientFd, cont, sizeof(cont) - 1);
    }

    std::string finalName = ResolveUniqueName(dir, safeName);
    std::string partPath = dir + "/." + finalName + ".part";
    std::string finalPath = dir + "/" + finalName;

    FILE* fp = std::fopen(partPath.c_str(), "wb");
    if (!fp) {
        SendResponse(clientFd, 500, "Internal Server Error", "application/json; charset=utf-8",
                     "{\"error\":\"failed to open target file\"}");
        return;
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        activeFile_ = finalName;
    }
    activeTotalBytes_.store(contentLength);
    activeReceivedBytes_.store(0);

    int64_t remaining = contentLength;
    bool ok = true;

    if (!initialBody.empty() && remaining > 0) {
        size_t toWrite = static_cast<size_t>(std::min<int64_t>(remaining, static_cast<int64_t>(initialBody.size())));
        if (std::fwrite(initialBody.data(), 1, toWrite, fp) != toWrite) {
            ok = false;
        } else {
            remaining -= static_cast<int64_t>(toWrite);
            activeReceivedBytes_.fetch_add(static_cast<int64_t>(toWrite));
        }
    }

    std::vector<char> ioBuf(kStreamBufSize);
    while (ok && remaining > 0 && running_.load()) {
        size_t want = static_cast<size_t>(std::min<int64_t>(remaining, static_cast<int64_t>(ioBuf.size())));
        ssize_t n = recv(clientFd, ioBuf.data(), want, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            ok = false;
            break;
        }
        if (std::fwrite(ioBuf.data(), 1, static_cast<size_t>(n), fp) != static_cast<size_t>(n)) {
            ok = false;
            break;
        }
        remaining -= static_cast<int64_t>(n);
        activeReceivedBytes_.fetch_add(static_cast<int64_t>(n));
    }

    std::fclose(fp);

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        activeFile_.clear();
    }
    activeReceivedBytes_.store(0);
    activeTotalBytes_.store(0);

    if (!ok || remaining != 0) {
        std::remove(partPath.c_str());
        SendResponse(clientFd, 499, "Client Closed Request", "application/json; charset=utf-8",
                     "{\"error\":\"incomplete upload\"}");
        return;
    }

    if (std::rename(partPath.c_str(), finalPath.c_str()) != 0) {
        std::remove(partPath.c_str());
        SendResponse(clientFd, 500, "Internal Server Error", "application/json; charset=utf-8",
                     "{\"error\":\"failed to finalize file\"}");
        return;
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        lastCompletedFile_ = finalName;
    }
    uploadedCount_.fetch_add(1);
    revision_.fetch_add(1);

    std::ostringstream oss;
    oss << "{\"ok\":true,\"name\":\"" << JsonEscape(finalName)
        << "\",\"size\":" << contentLength << "}";
    SendResponse(clientFd, 200, "OK", "application/json; charset=utf-8", oss.str());
}

void WifiTransferServer::HandleDelete(int clientFd, const std::string& query) {
    std::string rawName = QueryParam(query, "name");
    std::string safeName = SanitizeFileName(rawName);
    if (safeName.empty() || safeName != rawName) {
        SendResponse(clientFd, 400, "Bad Request", "application/json; charset=utf-8",
                     "{\"error\":\"invalid file name\"}");
        return;
    }
    std::string dir;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        dir = uploadDir_;
    }
    std::string target = dir + "/" + safeName;
    if (std::remove(target.c_str()) != 0) {
        SendResponse(clientFd, 404, "Not Found", "application/json; charset=utf-8",
                     "{\"error\":\"file not found\"}");
        return;
    }
    revision_.fetch_add(1);
    SendResponse(clientFd, 200, "OK", "application/json; charset=utf-8", "{\"ok\":true}");
}

} // namespace prism
