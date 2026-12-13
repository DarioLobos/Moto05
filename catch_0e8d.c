#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>

#define TARGET_VID 0x0e8d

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

int main(int argc, char *argv[]) {
    const char *usb_root = "/sys/bus/usb/devices";
    const char *filter_port = (argc > 1 && argv[1][0] != '\0') ? argv[1] : NULL;
    char sys_path[512], vid_str[16], pid_str[16], bus_str[16], dev_str[16];
    struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L }; /* 1 ms poll */

    if (filter_port) {
        printf("[*] Polling USB port '%s' (1 ms) — waiting for MediaTek VID 0x%04x...\n",
               filter_port, TARGET_VID);
    } else {
        printf("[*] Scanning ALL USB buses/ports (1 ms) — waiting for MediaTek VID 0x%04x...\n",
               TARGET_VID);
    }
    fflush(stdout);

    while (1) {
        DIR *dir = opendir(usb_root);
        if (dir) {
            struct dirent *ent;
            while ((ent = readdir(dir)) != NULL) {
                if (ent->d_name[0] == '.') continue;
                /* Skip interface entries like 1-9:1.0 */
                if (strchr(ent->d_name, ':') != NULL) continue;
                /* Skip root hubs like usb1, usb2 */
                if (strncmp(ent->d_name, "usb", 3) == 0) continue;

                if (filter_port && strcmp(ent->d_name, filter_port) != 0) {
                    continue;
                }

                snprintf(sys_path, sizeof(sys_path), "%s/%s/idVendor", usb_root, ent->d_name);
                if (read_sysfs_str(sys_path, vid_str, sizeof(vid_str)) == 0) {
                    uint16_t vid = (uint16_t)strtoul(vid_str, NULL, 16);
                    if (vid == TARGET_VID) {
                        pid_str[0] = bus_str[0] = dev_str[0] = '\0';
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/idProduct", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, pid_str, sizeof(pid_str));
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/busnum", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, bus_str, sizeof(bus_str));
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/devnum", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, dev_str, sizeof(dev_str));

                        printf("\n[+] CAUGHT MediaTek 0x%04x:%s on port '%s' (/dev/bus/usb/%03d/%03d)!\n",
                               vid, pid_str, ent->d_name, atoi(bus_str), atoi(dev_str));
                        fflush(stdout);
                        closedir(dir);
                        return 0;
                    }
                }
            }
            closedir(dir);
        }
        nanosleep(&ts, NULL);
    }
}
