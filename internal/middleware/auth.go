package middleware

import (
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/yunhou/users/internal/service"
)

const (
	ContextUserID = "user_id"
	ContextAppID  = "app_id"
	ContextScope  = "scope"
)

func JWTAuth(tokenSvc *service.TokenService) gin.HandlerFunc {
	return func(c *gin.Context) {
		auth := c.GetHeader("Authorization")
		if auth == "" || !strings.HasPrefix(auth, "Bearer ") {
			// error 符号名对齐 usage-stats.md §8（unauthorized）；附加字段，
			// 不改变既有 code/message 形状。
			jwtUnauthorized(c, "missing or invalid authorization header")
			return
		}

		tokenStr := strings.TrimPrefix(auth, "Bearer ")
		claims, err := tokenSvc.VerifyAccessToken(tokenStr)
		if err != nil {
			jwtUnauthorized(c, "invalid or expired token")
			return
		}

		c.Set(ContextUserID, claims.Subject)
		c.Set(ContextAppID, claims.AppID)
		c.Set(ContextScope, claims.Scope)
		c.Next()
	}
}

func jwtUnauthorized(c *gin.Context, message string) {
	body := gin.H{"code": 401, "error": "unauthorized", "message": message}
	if c.FullPath() == "/chat" || c.FullPath() == "/chat/models" {
		body["data"] = nil
	}
	c.AbortWithStatusJSON(http.StatusUnauthorized, body)
}
