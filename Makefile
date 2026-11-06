APP        := Yesir
BUNDLE_ID  := com.yesir.statusbar
DIST       := dist
APP_BUNDLE := $(DIST)/$(APP).app

# 编译打包签名的全部细节都在这个脚本里，Makefile 只负责转发。
# 想看能传什么参数：sh Tools/package-installer.sh --help
PACKAGE := sh Tools/package-installer.sh

# 代码签名身份。默认自动挑本机可用的证书（优先 Developer ID，其次 Apple
# Development），一个都没有才退回 ad-hoc 的 "-"。
#
# 为什么不直接用 ad-hoc：它每次编译出来的 cdhash 都不一样，TCC 只能靠 cdhash
# 认应用，于是重新编译后会出现「系统设置里开关是开的，但应用说没权限」。
#
# 需要指定别的证书就显式传入，命令行和环境变量都会覆盖自动探测：
#   make install SIGN_IDENTITY="Developer ID Application: 你的名字 (TEAMID)"
ifeq ($(origin SIGN_IDENTITY), undefined)
SIGN_IDENTITY := $(shell sh Tools/detect-signing-identity.sh)
endif

# 公证用的钥匙串配置名。第一次用先 make notary-setup 存一次凭据。
NOTARY_PROFILE ?= yesir

.PHONY: all help build icon bundle install run stop clean reset-permissions \
        installer dmg release publish notary-setup probe

# 判定链探针的源文件。用生产代码本身编译，不是另写一份，
# 所以探针看到的结果和 Yesir 里跑的完全一致。
PROBE_SOURCES := Tools/gate-probe.swift \
	Sources/Yesir/Core/MatchRules.swift \
	Sources/Yesir/Core/Preferences.swift \
	Sources/Yesir/Core/ActivityLog.swift \
	Sources/Yesir/Features/AutoAllow/AXHelper.swift \
	Sources/Yesir/Features/AutoAllow/AXButtonEngine.swift \
	Sources/Yesir/Features/AutoAllow/AllowCandidate.swift \
	Sources/Yesir/Features/AutoAllow/RuleSet.swift

all: bundle

help:
	@echo "Yesir —— macOS 状态栏工具"
	@echo ""
	@echo "  make run                构建、安装到 /Applications 并启动（最常用）"
	@echo "  make install            构建并安装，不启动"
	@echo "  make bundle             只在 dist/ 下打包，不安装"
	@echo "  make installer          生成图形安装器「安装 Yesir.app」（给别人用）"
	@echo "  make dmg                把安装器打成 dmg 磁盘映像（未公证，自己用）"
	@echo "  make release            正式分发：打包 + 公证 + 装订票据"
	@echo "  make publish            把 dist/ 里的产物发到 GitHub Release（应用内更新看它）"
	@echo "  make notary-setup       存一次公证凭据，只需做一次"
	@echo "  make stop               退出正在运行的 Yesir"
	@echo "  make probe APP=dev.kiro 盯住某个应用，看它的按钮为什么点了或没点"
	@echo "  make reset-permissions  清除权限记录，用于权限失效时重新授权"
	@echo "  make clean              删除构建产物"
	@echo ""
	@echo "打包的进阶用法（公证、指定版本号、换签名身份）直接调脚本："
	@echo "  sh Tools/package-installer.sh --help"
	@echo ""
	@echo "首次使用需要授权："
	@echo "  系统设置 → 隐私与安全性 → 辅助功能 → 打开 Yesir"
	@echo "  自动同意 AI 授权和清洁键盘依赖它；保持亮屏不需要任何权限。"
	@echo "  三个检测引擎恒定全开，其中 OCR 兜底引擎额外需要「屏幕录制」权限，"
	@echo "  没授权时会自动跳过，另外两个引擎照常工作。"
	@echo ""
	@echo "关于重装后权限失效："
	@echo "  当前签名身份：$(SIGN_IDENTITY)"
	@echo "  这是从本机钥匙串里自动挑的，签名固定，重新编译不会让已授予的权限失效。"
	@echo "  如果上面显示的是 \"-\"，说明本机没有可用证书，只能用 ad-hoc 签名："
	@echo "  每次编译哈希都会变，系统会当成另一个应用，权限随之失效。"
	@echo "  这种情况执行 make reset-permissions 后重新授权即可。"

# 以下四个目标都转给 Tools/package-installer.sh，打包逻辑只有那一份。
# 需要公证、改版本号、换签名身份这些进阶用法，直接调脚本：
#   sh Tools/package-installer.sh dmg --notarize <钥匙串配置名>
#   sh Tools/package-installer.sh dmg --version 1.1.0
icon:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) icon

# build 是 bundle 的别名，留着是因为老习惯
build bundle:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) app

installer:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) installer

dmg:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) dmg

# 正式分发：强化运行时签名 + 公证 + 装订票据 + Gatekeeper 实测。
# 换配置名：make release NOTARY_PROFILE=别的名字
release:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) dmg --notarize $(NOTARY_PROFILE)

# 把 dist/ 里现成的产物发到公开的发布仓库，应用内自升级就是查它。
# 先 make release，再 make publish。换仓库：make publish RELEASE_REPO=别的/仓库
publish:
	@RELEASE_REPO="$(RELEASE_REPO)" SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) publish

# 只需做一次：把 Apple ID 和 App 专用密码存进钥匙串
notary-setup:
	@SIGN_IDENTITY="$(SIGN_IDENTITY)" $(PACKAGE) --setup-notary $(NOTARY_PROFILE)

# 安装到 /Applications。固定安装路径很重要：TCC 权限记录跟路径绑定。
# stop 写在命令里而不是依赖里，保证一定在拷贝之前执行。
install: bundle
	@pkill -x $(APP) 2>/dev/null || true
	@rm -rf /Applications/$(APP).app
	@cp -R $(APP_BUNDLE) /Applications/
	@echo "已安装 → /Applications/$(APP).app"

run: install
	@open /Applications/$(APP).app
	@echo "已启动，看屏幕右上角状态栏"

stop:
	@pkill -x $(APP) 2>/dev/null || true

# 重新编译后 ad-hoc 签名的哈希会变，系统会认为这是"另一个应用"，
# 已授予的辅助功能权限随之失效。这条命令清掉旧记录，重新授权即可。
reset-permissions: stop
	@tccutil reset Accessibility $(BUNDLE_ID) 2>/dev/null || true
	@tccutil reset ScreenCapture $(BUNDLE_ID) 2>/dev/null || true
	@echo "已清除 $(BUNDLE_ID) 的权限记录，重新打开 Yesir 后再授权一次"

# 排查「为什么没点」/「为什么点错了」。跑的是生产代码里的扫描和闸门，
# 会把每个候选的位置、优先级、上下文和判定原因都打出来。
#
#   make probe APP=dev.kiro          盯 Kiro，默认 20 轮
#   make probe APP=com.microsoft ROUNDS=60
probe: APP ?= dev.kiro
probe: ROUNDS ?= 20
probe:
	@mkdir -p $(DIST)
	@swiftc -O $(PROBE_SOURCES) -o $(DIST)/gate-probe
	@$(DIST)/gate-probe $(APP) $(ROUNDS)

clean:
	@rm -rf .build $(DIST)
	@echo "已清理"
