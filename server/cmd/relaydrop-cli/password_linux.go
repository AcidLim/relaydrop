//go:build linux

package main

import (
	"bufio"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

// Linux 终端关回显读密码（标准库实现，不引入 x/term）。
// TCGETS/TCSETS 在 amd64/arm64 等主流架构上一致。
const (
	tcgets = 0x5401
	tcsets = 0x5402
	echo   = 0x00000008
)

func readPasswordNoEcho(f *os.File) (string, error) {
	fd := f.Fd()
	var oldState syscall.Termios
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, tcgets, uintptr(unsafe.Pointer(&oldState))); errno != 0 {
		// 不是真终端时退化为普通读一行。
		return readLine(f)
	}
	newState := oldState
	newState.Lflag &^= echo
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, tcsets, uintptr(unsafe.Pointer(&newState))); errno != 0 {
		return readLine(f)
	}
	defer syscall.Syscall(syscall.SYS_IOCTL, fd, tcsets, uintptr(unsafe.Pointer(&oldState)))
	return readLine(f)
}

func readLine(f *os.File) (string, error) {
	line, err := bufio.NewReader(f).ReadString('\n')
	if err != nil && line == "" {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}
