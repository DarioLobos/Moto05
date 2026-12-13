#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>

#define TARGET_BUS      "1"
#define TARGET_PORT     "9"      /* Matches usb 1-9 from your dmesg log */
#define TARGET_VID      0x0e8d   /* MediaTek Vendor ID (0e8d) */

static int read_sysfs_str(const char *path, char *buf, size_t len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    ssize_t n = read(fd, buf, len - 1);
    close(fd);
    if (n <= 0) return -1;
    buf[n] = '\0';
    char *nl = strchr(buf, '\n');
    if (nl) *nl = '\0';
    return 0;
}

int main(void) {
    char sys_path[256], vid_str[16], pid_str[16], bus_str[16], dev_str[16];
    const char *port_dir = "/sys/bus/usb/devices/" TARGET_BUS "-" TARGET_PORT;
    struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L }; /* 1 ms poll */

    printf("[*] Locking onto Bus %s Port %s — waiting strictly for VID 0x%04x...\n",
           TARGET_BUS, TARGET_PORT, TARGET_VID);

    while (1) {
        snprintf(sys_path, sizeof(sys_path), "%s/idVendor", port_dir);
        if (read_sysfs_str(sys_path, vid_str, sizeof(vid_str)) == 0) {
            uint16_t vid = (uint16_t)strtoul(vid_str, NULL, 16);
            if (vid == TARGET_VID) {
                snprintf(sys_path, sizeof(sys_path), "%s/idProduct", port_dir);
                read_sysfs_str(sys_path, pid_str, sizeof(pid_str));
                snprintf(sys_path, sizeof(sys_path), "%s/busnum", port_dir);
                read_sysfs_str(sys_path, bus_str, sizeof(bus_str));
                snprintf(sys_path, sizeof(sys_path), "%s/devnum", port_dir);
                read_sysfs_str(sys_path, dev_str, sizeof(dev_str));

                printf("\n[+] CAUGHT MediaTek 0x%04x:%s at /dev/bus/usb/%03d/%03d!\n",
                       vid, pid_str, atoi(bus_str), atoi(dev_str));
                return 0;
            }
        }
        nanosleep(&ts, NULL);
    }
}
