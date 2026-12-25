//go:build !linux

package main

import (
	"bufio"
	"os"
	"strings"
)

// 非 Linux 平台暂不关回显（首发平台为 Linux，见 AGENT.md）；
// 仍可通过环境变量 RELAYDROP_PASSWORD 避免在终端显示密码。
func readPasswordNoEcho(f *os.File) (string, error) {
	line, err := bufio.NewReader(f).ReadString('\n')
	if err != nil && line == "" {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}
