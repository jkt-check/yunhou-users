package router

import (
	"context"
	"log"
	"os"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"github.com/yunhou/users/internal/config"
	"github.com/yunhou/users/internal/handler"
	"github.com/yunhou/users/internal/inference/httpapi"
	"github.com/yunhou/users/internal/middleware"
	"github.com/yunhou/users/internal/repo"
	"github.com/yunhou/users/internal/service"
)

// usageTokenLimiter 是一路 per-user 限流器。handler 是 Setup 实际挂到路由上
// 的那个实例；rate/burst 是构造它时传给 middleware.RateLimitWithKey 的参数
// ——同一份值（不是另抄一份常量），所以读到的就是线上生效的配置。
type usageTokenLimiter struct {
	handler gin.HandlerFunc
	rate    float64
	burst   int
}

// usageTokenLimiters 持有 kaya token 用量面全部 per-user 限流器。字段就是
// Setup 挂到路由上的那些 handler；测试通过同一个构造函数拿同一批限流器，
// 避免"测试里另写一份常量"的假验证。
type usageTokenLimiters struct {
	batch       usageTokenLimiter
	backfill    usageTokenLimiter
	query       usageTokenLimiter
	coverage    usageTokenLimiter
	export      usageTokenLimiter
	delete      usageTokenLimiter
	deviceWrite usageTokenLimiter
}

// newUsageTokenLimiters 按 usage-stats.md §8 的每秒换算值构造用量面的 per-user
// 限流器：batch 2/s burst 20，backfill ~10/min burst 2，看板查询+设备读
// 20/s burst 100，coverage 1/s burst 30（独立桶），export ~5/min burst 2，
// DELETE ~6/min burst 3，设备写 ~10/min burst 5。
func newUsageTokenLimiters(ctx context.Context, userKey func(*gin.Context) string) usageTokenLimiters {
	return usageTokenLimiters{
		batch:       newUsageTokenLimiter(ctx, 2, 20, userKey),
		backfill:    newUsageTokenLimiter(ctx, 0.167, 2, userKey),
		query:       newUsageTokenLimiter(ctx, 20, 100, userKey),
		coverage:    newUsageTokenLimiter(ctx, 1, 30, userKey),
		export:      newUsageTokenLimiter(ctx, 0.0834, 2, userKey),
		delete:      newUsageTokenLimiter(ctx, 0.1, 3, userKey),
		deviceWrite: newUsageTokenLimiter(ctx, 0.167, 5, userKey),
	}
}

// newUsageTokenLimiter 构造一路限流器，并把构造参数一并记在返回值里。
func newUsageTokenLimiter(ctx context.Context, r float64, burst int, userKey func(*gin.Context) string) usageTokenLimiter {
	return usageTokenLimiter{
		handler: middleware.RateLimitWithKey(ctx, r, burst, userKey),
		rate:    r,
		burst:   burst,
	}
}

func Setup(
	ctx context.Context,
	engine *gin.Engine,
	healthPinger handler.Pinger,
	appRepo repo.AppRepo,
	auditLogRepo repo.AuditLogRepo,
	userRepo repo.UserRepo,
	identityRepo repo.SocialIdentityRepo,
	planRepo repo.PlanRepo,
	subRepo repo.SubscriptionRepo,
	sessionRepo repo.SessionRepo,
	tokenSvc *service.TokenService,
	authSvc *service.AuthService,
	subSvc *service.SubscriptionService,
	planSvc *service.PlanService,
	paymentSvc *service.PaymentService,
	webhookVerifier middleware.ChannelSignatureVerifier,
	wechatAPIv3Key []byte,
	providerTokenSvc *service.ProviderTokenService,
	quoteSvc *service.QuoteService,
	chatSvc *service.ChatService,
	chatAccessLog *log.Logger,
	githubOAuthSvc *service.GitHubOAuthService,
	wechatOAuthSvc *service.WeChatOAuthService,
	googleOAuthSvc *service.GoogleOAuthService,
	wechatOAuthMock bool,
	wechatPayMock bool,
	// appEnv is cfg.AppEnv: the production signal gating the dev-only
	// /test/login route. Anything not in config's non-production allowlist
	// (including the "prod" default) keeps the route unmounted.
	appEnv string,
	usageSvc *service.UsageService,
	// usageTokenSvc backs the kaya token-usage surface (usage-stats.md v1.2:
	// /user/usage/tokens/* + /user/devices). Nil leaves the whole surface
	// unmounted (fail closed, same posture as accessOps).
	usageTokenSvc *service.UsageTokenService,
	adminModelsHandler *httpapi.AdminModelsHandler,
	adminOps *httpapi.AdminOps,
	accessOps *httpapi.AccessOps,
	llmUsageSvc *service.LLMUsageService,
	relayHandler *handler.RelayHandler,
	adminOpsSvc *service.AdminOpsService,
	adminUsersSvc *service.AdminUsersService,
	// dashboardAppIDs is cfg.DashboardAppIDs: the allowlist of app IDs
	// permitted to use the dashboard 运营 surface below (audit I-2). An
	// empty list denies every app (fail closed) — cmd/server refuses to
	// start without DASHBOARD_APP_IDS, and this middleware is the defence-
	// in-depth gate for router mounts that bypass the startup check.
	dashboardAppIDs []string,
) {
	// Health check
	healthHandler := handler.NewHealthHandler(healthPinger)
	engine.GET("/healthz", healthHandler.Handle)

	// Handlers
	authHandler := handler.NewAuthHandler(authSvc, tokenSvc)
	appHandler := handler.NewAppHandler(appRepo, providerTokenSvc, auditLogRepo)
	subHandler := handler.NewSubscriptionHandler(subSvc)
	planHandler := handler.NewPlanHandler(planSvc, appRepo, quoteSvc)
	userHandler := handler.NewUserHandler(userRepo, identityRepo)
	paymentHandler := handler.NewPaymentHandler(paymentSvc)
	webhookHandler := handler.NewWebhookHandler(paymentSvc, wechatAPIv3Key, webhookVerifier, wechatPayMock)
	usageHandler := handler.NewUsageHandler(usageSvc)
	llmUsageHandler := handler.NewLLMUsageHandler(llmUsageSvc)
	adminOpsHandler := handler.NewAdminOpsHandler(adminOpsSvc)
	adminUsersHandler := handler.NewAdminUsersHandler(adminUsersSvc)

	// Public routes (rate limited)
	publicLimiter := middleware.RateLimit(ctx, 10, 20)
	// Prometheus 抓取端点。无条件暴露:即使 relay 禁用,进程级
	// Go/runtime collector 仍可工作;挂在 publicLimiter 后防抓取滥用。
	engine.GET("/metrics", publicLimiter, gin.WrapH(promhttp.Handler()))
	engine.GET("/.well-known/jwks.json", publicLimiter, authHandler.JWKS)
	engine.POST("/auth/refresh", publicLimiter, authHandler.RefreshToken)
	engine.POST("/auth/logout", publicLimiter, authHandler.Logout)
	// GitHub OAuth redirect flow — see handler.RegisterGitHubOAuthRoutes
	// and model.GitHubOAuthConfig for the boundary contract. Both
	// endpoints are public (no JWT — GitHub calls /callback directly);
	// they sit behind the public limiter like the other /auth/* routes.
	githubOAuthGroup := engine.Group("/auth/github", publicLimiter)
	handler.RegisterGitHubOAuthRoutes(githubOAuthGroup, githubOAuthSvc, appRepo, authSvc, tokenSvc)
	// WeChat OAuth redirect flow — same shape as GitHub. Both endpoints
	// are public (no JWT — WeChat calls /callback directly); they sit
	// behind the public limiter like the other /auth/* routes.
	wechatOAuthGroup := engine.Group("/auth/wechat", publicLimiter)
	handler.RegisterWeChatOAuthRoutes(wechatOAuthGroup, wechatOAuthSvc, appRepo, authSvc, wechatOAuthMock)
	// Google OAuth redirect flow (intl only) — same shape as GitHub/WeChat.
	// Both endpoints are public (no JWT — Google calls back via BFF); they
	// sit behind the public limiter like the other /auth/* routes.
	googleOAuthGroup := engine.Group("/auth/google", publicLimiter)
	handler.RegisterGoogleOAuthRoutes(googleOAuthGroup, googleOAuthSvc, appRepo, authSvc)
	// Dev-only login endpoint for the L3 e2e-ui suite. The route is only
	// registered when PAYPAL_L3_E2E_MODE=1 AND APP_ENV is a non-production
	// value — anywhere else the path does not exist at all, so a stray env
	// line in a production .env is the ONLY way to expose it, and
	// config.Validate hard-fails when that combines with a production
	// APP_ENV (the primary signal, independent of PAYPAL_ENV — audit C-1)
	// or PAYPAL_ENV=live. The handler keeps its own env check as defence
	// in depth. Mounted behind the public limiter for rate-limit friction.
	if os.Getenv("PAYPAL_L3_E2E_MODE") == "1" && !config.IsProductionEnv(appEnv) {
		engine.POST("/test/login", publicLimiter, authHandler.TestLogin)
	}

	// Public plan listing — unauthenticated so marketing pages and the BFF
	// can fetch the catalog without holding admin credentials. Plan IDs and
	// prices are public info (they appear on the marketing site).
	engine.GET("/apps/:id/plans", publicLimiter, planHandler.GetAppPlans)

	// User routes (JWT auth required)
	userGroup := engine.Group("/user")
	userGroup.Use(middleware.JWTAuth(tokenSvc))
	{
		userGroup.GET("/profile", userHandler.GetProfile)
		userGroup.PATCH("/profile", userHandler.UpdateProfile)
		userGroup.GET("/identities", userHandler.ListIdentities)
		userGroup.DELETE("/identities/:id", userHandler.UnbindIdentity)
		userGroup.GET("/subscriptions", subHandler.ListUserSubscriptions)
		userGroup.POST("/subscriptions", subHandler.CreateSubscription)
		userGroup.DELETE("/subscriptions/:id", subHandler.CancelSubscription)
		// M2: channel-aware self-management (Paddle). These live on the
		// payment handler because they drive the channel client + tx
		// machinery; the routes hang under /user/subscriptions per the
		// website contract.
		userGroup.POST("/subscriptions/:id/cancel", paymentHandler.CancelSubscriptionByID)
		userGroup.POST("/subscriptions/:id/change-plan", paymentHandler.ChangeSubscriptionPlanByID)

		// Usage heartbeat (2026-09-04-usage-analytics-design.md §3.3):
		// kaya sends one 5-min beat per login session, batched ≤100 when
		// flushing the offline buffer. Per-USER bucket (30/min sustained,
		// burst 10) — a per-IP bucket would collapse all users behind one
		// NAT into a single shared allowance. The key func runs after
		// JWTAuth, so ContextUserID is always set here.
		usageLimiter := middleware.RateLimitWithKey(ctx, 0.5, 10, func(c *gin.Context) string {
			return c.GetString(middleware.ContextUserID)
		})
		userGroup.POST("/usage/heartbeat", usageLimiter, usageHandler.PostHeartbeat)

		// kaya token 用量统计（usage-stats.md v1.2，migration 047）。全部
		// 端点身份只来自 JWT sub；请求体 user_id 一律忽略。限流全部 per-user
		//（RateLimitWithKey 在 JWTAuth 之后跑，ContextUserID 必已设置）：
		// batch 2/s burst 20，backfill ~10/min burst 2，看板查询+设备读
		// 20/s burst 100，coverage 1/s burst 30（独立桶），export ~5/min
		// burst 2（契约 §8 限流建议的每秒换算）。DELETE ~6/min burst 3、
		// 设备写 ~10/min burst 5（PR #61 review M6：窗口删除每次写墓碑，
		// 不限流则墓碑无界增长）。nil = 整块不挂载（fail closed）。
		//
		// 中间件顺序：JWT → per-user 限流器 → 查询缓存（仅 GET 查询）→
		// handler。限流在缓存之前，所以缓存命中同样消耗令牌——看板 10 个
		// 页面 × 8 个查询的突发要靠 20/100 放行，不能指望缓存兜底。
		if usageTokenSvc != nil {
			usageTokenHandler := handler.NewUsageTokenHandler(usageTokenSvc)
			userKey := func(c *gin.Context) string { return c.GetString(middleware.ContextUserID) }
			limiters := newUsageTokenLimiters(ctx, userKey)
			// 看板查询的进程内响应缓存：5 秒桶内同一用户 + 同一路由 + 同一组
			// 查询参数的请求共享结果，并发 miss 合并成一次下游执行；写成功后
			// 按用户代次失效。缓存是进程内的，多实例新鲜度由 TTL 兜底。
			queryCache := middleware.NewUsageQueryCache(5*time.Second, nil)
			queryCacheRead := queryCache.Handle(userKey)
			queryCacheInvalidate := queryCache.InvalidateOnSuccess(userKey)

			userGroup.POST("/usage/tokens/batch", limiters.batch.handler, queryCacheInvalidate, usageTokenHandler.PostBatch)
			userGroup.POST("/usage/tokens/backfill", limiters.backfill.handler, queryCacheInvalidate, usageTokenHandler.PostBackfill)
			userGroup.GET("/usage/tokens/summary", limiters.query.handler, queryCacheRead, usageTokenHandler.GetSummary)
			userGroup.GET("/usage/tokens/breakdown", limiters.query.handler, queryCacheRead, usageTokenHandler.GetBreakdown)
			userGroup.GET("/usage/tokens/timeseries", limiters.query.handler, queryCacheRead, usageTokenHandler.GetTimeseries)
			// coverage 是配置发现（bucket_size/retention_days/export_max_rows），
			// 独立 1/s burst 30 桶且不缓存——看板流量不该挤掉上传前的发现请求。
			userGroup.GET("/usage/tokens/coverage", limiters.coverage.handler, usageTokenHandler.GetCoverage)
			// export 直出文件流且带 X-Result-* 头，不进缓存。
			userGroup.GET("/usage/tokens/export", limiters.export.handler, usageTokenHandler.GetExport)
			userGroup.DELETE("/usage/tokens", limiters.delete.handler, queryCacheInvalidate, usageTokenHandler.DeleteTokens)
			userGroup.POST("/devices", limiters.deviceWrite.handler, queryCacheInvalidate, usageTokenHandler.PostDevice)
			userGroup.GET("/devices", limiters.query.handler, queryCacheRead, usageTokenHandler.ListDevices)
			userGroup.PATCH("/devices/:id", limiters.deviceWrite.handler, queryCacheInvalidate, usageTokenHandler.PatchDevice)
			userGroup.DELETE("/devices/:id", limiters.deviceWrite.handler, queryCacheInvalidate, usageTokenHandler.DeleteDevice)
		}

		// Kaya Coding Plan Task 5: customer API-key self-management
		// (/user/api-keys). Ownership derives from ContextUserID set by
		// JWTAuth above — never from request-body fields. A nil
		// accessOps.UserAPIKeys leaves the surface unmounted (fail closed,
		// mirroring the Task 4 operator write surface).
		if accessOps != nil && accessOps.UserAPIKeys != nil {
			accessOps.UserAPIKeys.Register(userGroup)
		}

		// Kaya Coding Plan Task 11: customer quota/usage/subscription read
		// views (/user/model-*). Same ownership rule (JWT identity only);
		// nil handlers stay unmounted (fail closed).
		if accessOps != nil && accessOps.UserQuotas != nil {
			accessOps.UserQuotas.Register(userGroup)
		}
		if accessOps != nil && accessOps.UserUsage != nil {
			accessOps.UserUsage.Register(userGroup)
		}
		if accessOps != nil && accessOps.UserSubscriptions != nil {
			accessOps.UserSubscriptions.Register(userGroup)
		}
		// Kaya Coding Plan Task 14: customer wallet (/user/wallet*) — 余额
		// 总览/流水/套餐外开关/PAYG 开启；归属仅来自 JWT 身份。
		if accessOps != nil && accessOps.UserWallet != nil {
			accessOps.UserWallet.Register(userGroup)
		}
	}

	// Kaya Coding Plan Task 5/8: the standard-protocol /v1 surface. The
	// group fixes the auth chain — per-IP limiter as the outer perimeter
	// guard, then customer API-key authentication with per-Key/account RPM
	// buckets — so no /v1 route can ever be registered unauthenticated.
	// This chain is independent of the operator surface: X-App-Secret is
	// not a customer credential (设计 §9.2).
	if accessOps != nil && accessOps.V1Auth != nil {
		// 外围防滥用（每 IP）保留；业务速率限制（RPM/TPM）在业务准入里
		// 统一执行（Task 4：PostgreSQL 共享，跨实例/跨 Key/跨 /chat 与 /v1）。
		//
		// 拒绝形状由入口协议决定：/v1/* 绝不套管理 envelope（设计 §9.1），
		// 所以这里注入协议原生的响应器（OpenAI error 对象 / Anthropic 原生
		// 结构），而不是通用中间件默认的管理 envelope。
		v1 := engine.Group("/v1",
			middleware.RateLimitWithResponder(ctx, 60, 120, httpapi.V1RateLimitResponder),
			accessOps.V1Auth)
		// Task 8 protocol routes: the native OpenAI shapes, never the
		// management envelope (设计 §9.1). Nil handlers stay unmounted.
		if accessOps.V1Models != nil {
			v1.GET("/models", accessOps.V1Models.List)
		}
		if accessOps.V1ChatCompletions != nil {
			v1.POST("/chat/completions", accessOps.V1ChatCompletions.Create)
		}
		// Task 13 protocol routes: Anthropic Messages / OpenAI Responses
		// native surfaces (same auth chain, same gateway闸门).
		if accessOps.V1Messages != nil {
			v1.POST("/messages", accessOps.V1Messages.Create)
		}
		if accessOps.V1Responses != nil {
			v1.POST("/responses", accessOps.V1Responses.Create)
		}
	}

	// App routes (internal service auth)
	appLimiter := middleware.RateLimit(ctx, 30, 60)
	appGroup := engine.Group("/apps")
	appGroup.Use(appLimiter, middleware.InternalAppAuth(appRepo))
	{
		appGroup.GET("", appHandler.ListApps)
		appGroup.GET("/:id", appHandler.GetApp)
		appGroup.GET("/:id/provider-token/:channel", appHandler.GetProviderToken)
	}

	// JWT-authenticated quote endpoint — user must be logged in to ask for a
	// subscription price. Mounted at engine level (not under appGroup) so the
	// path stays /apps/:id/quote without colliding with InternalAppAuth that
	// wraps the other /apps/:id routes.
	engine.POST("/apps/:id/quote", appLimiter, middleware.JWTAuth(tokenSvc), planHandler.PostQuote)

	// Chat proxy — JWT-authenticated, subscription-gated DeepSeek streaming
	// endpoint for consumer apps (kaya). Sits outside the 20s request
	// timeout (see cmd/server timeoutMiddleware skip list) because the SSE
	// stream can legitimately run longer; its own limiter bucket is tighter
	// than the generic app bucket because every call spends upstream tokens.
	//
	// Task 8 迁移开关：accessOps.KayaChat 非空时 /chat 由 inference 网关
	// facade 服务（INFERENCE_KAYA_CHAT_GATEWAY=1），否则保持旧 DeepSeek
	// 直通。两条路径共用同一 handler（鉴权、限流、审计日志、SSE relay、
	// 错误 shape 不变）。
	// Independent per-user buckets keep picker refreshes and shared NATs
	// from consuming the tool loop's burst allowance.
	chatKey := func(c *gin.Context) string { return c.GetString(middleware.ContextUserID) }
	reject := func(c *gin.Context, retry string) {
		c.Header("Retry-After", retry)
		c.AbortWithStatusJSON(429, gin.H{"code": 429, "data": nil, "message": "too many requests"})
	}
	chatLimiter := middleware.RateLimitWithKeyResponder(ctx, 20, 60, chatKey, reject)
	modelsLimiter := middleware.RateLimitWithKeyResponder(ctx, 10, 20, chatKey, reject)
	var chatStreamSvc service.ChatStreamer = chatSvc
	if accessOps != nil && accessOps.KayaChat != nil {
		accessOps.KayaChat.Membership = chatSvc
		chatStreamSvc = accessOps.KayaChat
	}
	chatHandler := handler.NewChatHandler(chatStreamSvc, chatAccessLog)
	engine.POST("/chat", middleware.JWTAuth(tokenSvc), chatLimiter, chatHandler.StreamChat)
	// GET /chat/models (Kaya 模型选择契约):facade 路径用 inference 目录
	// (N4a:无计费账号 → 403 对齐 legacy);否则用多模型 ChatService 的权益视图。
	if accessOps != nil && accessOps.KayaChatModels != nil {
		accessOps.KayaChatModels.Membership = chatSvc
		engine.GET("/chat/models", middleware.JWTAuth(tokenSvc), modelsLimiter, accessOps.KayaChatModels.List)
	} else {
		engine.GET("/chat/models", middleware.JWTAuth(tokenSvc), modelsLimiter, chatHandler.GetModels)
	}

	// Relay(kaya 远程控制)。relayHandler 为 nil = relay 禁用(RELAY_TICKET_SECRET 未配置)。
	if relayHandler != nil {
		// 签发限流 30/min/user(spec §3.1):r=0.5/s,burst=30。
		// JWTAuth 在前,key func 才能读到 user_id。
		ticketLimiter := middleware.RateLimitWithKey(ctx, 0.5, 30, func(c *gin.Context) string {
			return c.GetString(middleware.ContextUserID)
		})
		engine.POST("/relay/ticket", middleware.JWTAuth(tokenSvc), ticketLimiter, relayHandler.IssueTicket)
		// WS 长连接:不走 JWTAuth(ticket 在 hello 首帧内鉴权,spec §7),
		// 且在 timeoutMiddleware 的 skip 列表中(main.go)。
		engine.GET("/relay/ws", relayHandler.ServeWS)
	}

	// Admin routes for plan management (internal service auth)
	adminLimiter := middleware.RateLimit(ctx, 30, 60)
	adminGroup := engine.Group("/admin")
	adminGroup.Use(adminLimiter, middleware.InternalAppAuth(appRepo))
	{
		// Plan management
		adminGroup.GET("/plans", planHandler.ListPlans)
		adminGroup.GET("/plans/:id", planHandler.GetPlan)
		adminGroup.POST("/plans", planHandler.CreatePlan)
		adminGroup.PATCH("/plans/:id", planHandler.UpdatePlan)
		adminGroup.DELETE("/plans/:id", planHandler.DeletePlan)

		// App management
		adminGroup.POST("/apps", appHandler.CreateApp)
		adminGroup.PATCH("/apps/:id", appHandler.UpdateApp)
		// Secret rotation: dedicated endpoint so it has its own audit trail
		// and a response shape that always returns the new plaintext once.
		adminGroup.POST("/apps/:id/rotate-secret", appHandler.RotateSecret)

		// Usage analytics stats (2026-09-04-usage-analytics-design.md §3.3):
		// DAU/WAU/MAU, usage duration, and new-user counts over the
		// usage_events heartbeat table. Consumed by manual API calls / SQL
		// for now — no ops dashboard in v1.
		adminGroup.GET("/stats/active", usageHandler.GetActiveStats)
		adminGroup.GET("/stats/usage-duration", usageHandler.GetUsageDuration)
		adminGroup.GET("/stats/new-users", usageHandler.GetNewUsers)

		// Inference model catalog (Kaya Coding Plan Task 3): read-only
		// model/deployment/revision queries. Write endpoints (create/edit/
		// publish/rollback) are mounted below under the Task 4 operator
		// authorization chain — the read-only surface stays available to
		// verified internal apps, writes require the verified user JWT +
		// service identity combo AND the models:manage permission.
		adminModelsHandler.RegisterReadOnly(adminGroup)

		// Task 4: operator write surface — catalog writes (models:manage),
		// credential lifecycle (credentials:manage), operator administration
		// (admin role). The chain is InternalAppAuth (ancestor group) +
		// JWTAuth + per-permission authorization middleware; a nil adminOps
		// leaves the entire write surface unmounted (defence in depth for
		// tests and misconfigured builds).
		if adminOps != nil {
			opsGroup := adminGroup.Group("")
			opsGroup.Use(middleware.JWTAuth(tokenSvc))
			adminOps.Mount(opsGroup)
		}

		// LLM token metering aggregates (migration 022).
		adminGroup.GET("/stats/llm-usage", llmUsageHandler.GetByModel)

		// Dashboard 运营 API(dashboard-admin-api spec):运营指标、用户
		// 搜索/详情、VIP 加时长。挂在 InternalAppAuth 链内的一个子组,
		// 外加 DashboardAllowlist(audit I-2):仅 DASHBOARD_APP_IDS 白名单
		// 内的 app 可用 —— 否则任一持有效 app secret 的内部服务都能读
		// 邮箱 PII / 写 VIP。白名单为空 = 全部 403(fail closed),cmd/server
		// 在启动时即以空名单拒启。审计归因沿用 admin:<appID>(见
		// adminActorID);按人归因需 dashboard 鉴权改造,不在本次范围。
		dashboardGroup := adminGroup.Group("")
		dashboardGroup.Use(middleware.DashboardAllowlist(dashboardAppIDs))
		dashboardGroup.GET("/ops/metrics", adminOpsHandler.GetMetrics)
		dashboardGroup.GET("/users/search", adminUsersHandler.SearchUsers)
		dashboardGroup.GET("/users/:id", adminUsersHandler.GetUser)
		dashboardGroup.POST("/users/:id/vip", adminUsersHandler.AddVip)
	}

	// Payment routes (JWT auth, user-scoped).
	// Per design doc + webhook doc §3, webhooks have their own rate limit
	// bucket (looser) and signature verification instead of JWT.
	paymentGroup := engine.Group("/payments")
	paymentGroup.Use(middleware.JWTAuth(tokenSvc), middleware.RateLimit(ctx, 30, 60))
	{
		// Order lifecycle
		paymentGroup.POST("/orders", paymentHandler.CreateOrder)
		paymentGroup.GET("/orders", paymentHandler.ListOrders)
		paymentGroup.GET("/orders/:id", paymentHandler.GetOrder)
		paymentGroup.DELETE("/orders/:id", paymentHandler.CancelOrder)
		paymentGroup.POST("/orders/:order_id/confirm", paymentHandler.ConfirmOrder)

		// Channel-managed subscription self-service (Paddle): cancel takes
		// effect at period end; upgrade is monthly→yearly with proration.
		paymentGroup.POST("/subscription/cancel", paymentHandler.CancelChannelSubscription)
		paymentGroup.POST("/subscription/upgrade", paymentHandler.UpgradeChannelSubscription)

		// Payment reads
		paymentGroup.GET("", paymentHandler.ListPayments)
		paymentGroup.GET("/:id", paymentHandler.GetPayment)
		paymentGroup.GET("/:id/refunds", paymentHandler.ListPaymentRefunds)
	}

	// Refund routes (separate prefix per design doc).
	// POST /refunds 是资金出账操作:service 层只做金额上限校验、部分退款
	// 不回收权益,任意用户 JWT 直调在 v2 接入真实渠道退款客户端后即为
	// 套现漏洞(安全审计 2026-10)。因此收紧为 InternalAppAuth(内部应用/
	// 运营工具专用,与 /admin 组同一信任锚);代码库目前无 admin 角色 JWT
	// 判定手段,若未来引入 operator JWT 可按 opsGroup 模式追加。
	// GET /refunds/:id 保持用户 JWT(service 层做 ownership 校验)。
	refundWriteGroup := engine.Group("/refunds")
	refundWriteGroup.Use(middleware.RateLimit(ctx, 30, 60), middleware.InternalAppAuth(appRepo))
	{
		refundWriteGroup.POST("", paymentHandler.CreateRefund)
	}
	refundGroup := engine.Group("/refunds")
	refundGroup.Use(middleware.JWTAuth(tokenSvc), middleware.RateLimit(ctx, 30, 60))
	{
		refundGroup.GET("/:id", paymentHandler.GetRefund)
	}

	// Webhook endpoints — separate rate limit bucket (looser), signature
	// verification instead of JWT. See webhook doc §3 / §4.
	webhookLimiter := middleware.RateLimit(ctx, 200, 400)
	webhookGroup := engine.Group("/webhooks/payment")
	webhookGroup.Use(webhookLimiter, middleware.WebhookSignature(webhookVerifier))
	{
		webhookGroup.POST("/:channel", webhookHandler.Handle)
	}
}
