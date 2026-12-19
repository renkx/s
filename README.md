##### openssl req -x509 -nodes -days 3650 -newkey rsa:2048 -keyout ./nginx.key -out ./nginx.crt

##### 好用的命令
```shell
## 系统信息查看脚本
wget -qO- bench.sh | bash
bash <(wget -qO- https://down.vpsaff.net/linux/speedtest/superbench.sh)
# 服务器的GB5测试
bash <(curl -sL bash.icu/gb5)
## 检测解锁状态
bash <(curl -L -s https://raw.githubusercontent.com/lmc999/RegionRestrictionCheck/main/check.sh)
bash <(curl -L -s check.unlock.media)
bash <(curl -L -s check.unlock.media) -P http://127.0.0.1:10801
bash <(curl -L -s media.ispvps.com)
bash <(curl -L -s media.ispvps.com) -P http://127.0.0.1:10801
bash <(curl -L -s https://github.com/1-stream/RegionRestrictionCheck/raw/main/check.sh)
## XY质量体检脚本 https://github.com/xykt
bash <(curl -sL https://Check.Place)
## VPS融合怪服务器测评脚本
bash <(wget -qO- bash.spiritlhl.net/ecs)
## 检测ChatGPT是否可用
bash <(curl -sSL https://raw.githubusercontent.com/Netflixxp/chatGPT/main/chat.sh)
## 循环消耗入站流量
screen -dmS run bash -c "while true; do yt-dlp -o '~/test.mp4' -f 247 https://www.youtube.com/watch?v=fItf_CEb3jw && rm ~/test.mp4; done;"

## wgcf ipv6安装
[nodeseek](https://www.nodeseek.com/post-23836-1)
wget -N https://gitlab.com/fscarmen/warp/-/raw/main/menu.sh && bash menu.sh

curl -s http://ipv4.icanhazip.com 
curl -s http://ipv6.icanhazip.com
curl -s4 ip.sb
curl -s6 ip.sb

# 查看当前bbr
modinfo tcp_bbr

# 好用的shell工具箱
curl -sS -O https://raw.githubusercontent.com/kejilion/sh/main/kejilion.sh && chmod +x kejilion.sh && ./kejilion.sh

## 独有的.env配置，创建软连接
[ -f ~/ag/conf/default/docker.env ] && ln -sf ~/ag/conf/default/docker.env ~/ag/.env

## acme命令动态配置域名证书
curl -sSL https://raw.githubusercontent.com/renkx/s/main/acme/acme.sh | bash -s -- ~/ag/conf/default/acme.conf
curl -sSL https://gitee.com/renkx/ss/raw/main/acme/acme.sh | bash -s -- ~/ag/conf/default/acme.conf

# TCP加速 内核升级
bash <(curl -sSL https://raw.githubusercontent.com/ylx2016/Linux-NetSpeed/master/tcpx.sh)

## 程序安装 github
curl -sSL "https://raw.githubusercontent.com/renkx/s/main/install_tool.sh?v=$(date +%s)" | bash -s --

## 程序安装 gitee
curl -sSL "https://gitee.com/renkx/ss/raw/main/install_tool.sh?v=$(date +%s)" | bash -s --
```

##### iptablesUtils [github](https://github.com/arloor/iptablesUtils)
```shell
# github
bash <(curl -fsSL https://raw.githubusercontent.com/arloor/iptablesUtils/master/natcfg.sh)
# 国内
bash <(curl -fsSL https://www.arloor.com/sh/iptablesUtils/natcfg.sh)
# 以下是改版，上面旧脚本不要使用了
bash <(curl -fsSL https://raw.githubusercontent.com/renkx/s/main/iptablesUtils/natcfg.sh)
bash <(curl -fsSL https://gitee.com/renkx/ss/raw/main/iptablesUtils/natcfg.sh)
# 卸载
bash <(curl -fsSL https://raw.githubusercontent.com/renkx/s/main/iptablesUtils/dnat-uninstall.sh)
# 上传配置文件后，选择“设置配置文件路径”，输入其绝对路径；留空可恢复默认路径
# 旧的 /etc/dnat/conf 软链接方式仍然兼容
# 实时查看日志
journalctl -u dnat -f
# 说明：其他用户态（比如 realm、nginx）比 iptables（内核态/NAT）会在转发机上产生 2 条 conntrack 记录（客户端<->转发机，转发机<->落地机）
# 目前用itdog发送大量tcp测试，realm的一个转发端口崩了，会导致其他所有的都崩溃，除非一个端口一个docker容器
# Nginx 是 worker进程隔离，不会出现一个不行都不行的情况，但只要是用户态的，conntrack消耗都会是内核态的2倍
# 但是 iptables是内核态，【用户态的重试机制和缓存优化】就压根不会，导致会出问题（AI可查关键词）
```

`natcfg.sh` 默认使用 `/etc/dnat/conf`。也可在菜单中选择“设置配置文件路径”，输入已存在、
可读取的配置文件绝对路径，例如 `/root/ag/conf/default/dnatconf`；路径会被记住，以后直接上传更新该文件即可。
留空可恢复默认路径，现有软链接仍可使用。切换路径时会确认：空配置会清空现有转发；
配置文件不存在或无法读取时会保留现有规则并记录错误。建议先上传临时文件再原子重命名，
避免服务读到上传过程中的不完整内容。菜单中的增加和删除操作也会修改选定的配置文件。
卸载会删除 `/etc/dnat`，但不会删除该目录外的自定义配置文件。

配置每行格式为 `本地端口>目标域名或IP:目标端口`，例如
`443>example.com:443` 或 `443>[2001:db8::1]:443`。同时转发 TCP 和 UDP，默认允许所有来源访问这些端口。
脚本使用独立的 iptables/ip6tables 链、ipset 和 MASQUERADE。TCP/UDP 的 FORWARD 放行使用目标地址、
协议和端口匹配 ipset，并要求连接经过 DNAT；其他规则若将不同入口端口 DNAT 到相同目标，也可能被放行。
RELATED 连接仍按原始端口和目标逐条匹配；DNAT 和 SNAT 规则也仍然逐条匹配。
DNS 暂时失败时仅复用相同域名的缓存；
DNS 正常返回无对应地址族记录时会移除该地址族的规则。没有匹配缓存时会暂停该目标的对应地址族转发；
旧版无域名信息的缓存不会被复用，因此升级时若 DNS 失败可能暂时中断该目标。

升级前请先备份配置及现有防火墙规则，并确保有控制台等带外登录方式。首次启动会迁移带
`dnat_rule` 注释的旧规则；现有防火墙、Docker 和云安全组的规则顺序仍可能阻止转发。
规则按地址族及表分阶段提交，并非跨表原子更新；失败会记录日志并尝试回滚 FORWARD 链。
修改或删除规则不会清除已有 conntrack 连接，已有连接可能继续使用旧目标直到超时。

启用 IPv6 转发前，脚本会为实际出口上原本启用 RA 的接口设置 `accept_ra=2`，以保持 RA 接收；
如果 IPv6 转发已开启，则不更改 RA 设置。卸载不会恢复这些内核参数，请按机器网络配置自行检查。
缓存存放在 `/etc/dnat/`；ipset 使用 `dnatcfg4`、`dnatcfg6` 及对应的 `_stg` 临时集合，
更新时通过 swap 切换，卸载时会清理这些集合。可在 Linux 上运行
`bash iptablesUtils/test_natcfg.sh` 检查配置解析及 DNS 缓存行为。

##### NextTrace [github](https://github.com/nxtrace/NTrace-core) [github cn](https://github.com/nxtrace/NTrace-core/blob/main/README_zh_CN.md)
```shell
# Linux 安装
curl nxtrace.org/nt |bash
# 网络测速脚本
curl -fsSL git.io/speedtest-cli.sh | bash
```

##### bin456789 [github地址](https://github.com/bin456789/reinstall)
```shell
# 国外服务器：
curl -O https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh || wget -O ${_##*/} $_ && bash reinstall.sh debian 13 --password '88889999' --ssh-port '12722'

# 国内服务器：
curl -O https://cnb.cool/bin456789/reinstall/-/git/raw/main/reinstall.sh || wget -O ${_##*/} $_ && bash reinstall.sh debian 13 --password '88889999' --ssh-port '12722'

## 当前才能DD的：搬瓦工、aws，阿里抢占式ecs自定义alpine镜像、rcf的机器
```

##### LeitboGi0ro [github地址](https://github.com/leitbogioro/Tools) [nodeseek地址](https://www.nodeseek.com/post-9383-1)
```shell
# github 脚本下载
curl -O https://raw.githubusercontent.com/leitbogioro/Tools/master/Linux_reinstall/InstallNET.sh || wget -O ${_##*/} $_ && bash InstallNET.sh -debian 13 -pwd '88889999' -port 12722
# github 脚本下载 清华大学开源软件镜像
curl -O https://raw.githubusercontent.com/leitbogioro/Tools/master/Linux_reinstall/InstallNET.sh || wget -O ${_##*/} $_ && bash InstallNET.sh -debian 13 -pwd '88889999' -port 12722 -mirror "http://mirrors.tuna.tsinghua.edu.cn/debian"

# gitee 脚本下载
curl -O https://gitee.com/mb9e8j2/Tools/raw/master/Linux_reinstall/InstallNET.sh || wget -O ${_##*/} $_ && bash InstallNET.sh -debian 13 -pwd '88889999' -port 12722
# gitee 脚本下载 清华大学开源软件镜像
curl -O https://gitee.com/mb9e8j2/Tools/raw/master/Linux_reinstall/InstallNET.sh || wget -O ${_##*/} $_ && bash InstallNET.sh -debian 13 -pwd '88889999' -port 12722 -mirror "http://mirrors.tuna.tsinghua.edu.cn/debian"

## 当前不能DD的：搬瓦工（有几率无线重启）、aws（重启就断连）、阿里抢占式ecs自定义alpine镜像（各种报错）、rcf的机器
```

```shell
## debian 系统更新
apt update -y && apt full-upgrade -y && apt autoremove -y && apt autoclean -y
```

[私有agConf](https://github.com/renkx/myconf/tree/agconf)

[docker容器脚本](./README_D.md)

[归档](./README_ARCHIVE.md)

##### 相关说明
```shell
## linode DD遇到问题：https://github.com/leitbogioro/Tools/issues/87
## linode、vultr 遇到网络问题，网卡 auto 改为 allow-hotplug，dd脚本参数加：--autoplugadapter "0"
## aws的新加坡比较好用，天津只是偶尔波动大。日本的北京晚高峰特别烂
## misaka 21$ PCCW线路，晚高峰联通爆炸
## 搬瓦工迁移之后连不上网，有可能是 /etc/network/interfaces 的配置和 ip a 看到的不一样，改一下就行，改完重启：systemctl restart networking
## 如果网络配置文件被反复修改导致网络连接不上，就锁死：chattr +i /etc/network/interfaces

#####
## 重启后一定要执行 sysctl -a | grep conntrack ，查看 conntrack_max 是不是200+万，有些参数重启后不生效
## systemctl status systemd-sysctl.service 可以看下具体报错
## 会出现【nf_conntrack: nf_conntrack: table full, dropping packet】错误，用itdog一直发送tcping就会产生
## 执行生效命令：sysctl --system
## 原因：安装docker造成的，docker启动时会重写某些nf内核配置
# 一条命令监控状态
watch -n 1 "echo '--- Conntrack 实时状态 ---' && \
count=\$(cat /proc/sys/net/netfilter/nf_conntrack_count) && \
max=\$(cat /proc/sys/net/netfilter/nf_conntrack_max) && \
buckets=\$(cat /sys/module/nf_conntrack/parameters/hashsize) && \
slab_data=\$(awk '/^nf_conntrack / {print \$4, \$2}' /proc/slabinfo) && \
echo \"\$slab_data\" | awk -v c=\"\$count\" -v m=\"\$max\" -v b=\"\$buckets\" '{ \
    os=\$1; no=\$2; mem_kb=(os*no)/1024; \
    printf \"当前连接: %d\n\", c; \
    printf \"最大限制: %d\n\", m; \
    printf \"使用率: %.2f%%\n\", (c/m)*100; \
    printf \"平均桶负载: %.2f\n\", c/b; \
    printf \"----------------------------\n\"; \
    printf \"单个对象大小: %d Bytes\n\", os; \
    printf \"当前分配对象: %d\n\", no; \
    printf \"内存占用(KB): %.2f KB\n\", mem_kb; \
    printf \"内存占用(MB): %.4f MB\n\", mem_kb/1024 \
}'"
#####

## debian 12之前，系统日志：/var/log/messages，之后为 journalctl -ef
## https://www.debian.org/releases/stable/i386/release-notes/ch-information.zh-cn.html#changes-to-system-logging
```

#### [系统安装步骤](https://app.yinxiang.com/fx/4c75d6ad-a9fa-4aff-8914-28a19b7ad9a0)