/* gnss_serial.c - prints the device serial from ./gnss/.sys_cal.dat
 * Run with working directory /home/debian.  Exit 0 = printed, 1 = none.
 * Build: gcc -O2 gnss_serial.c serial_reader.c -o gnss_serial            */
#include <stdio.h>
#include "serial_reader.h"

int main(void)
{
    char s[128];
    if (read_device_serial(s, (int)sizeof(s)) != 1) return 1;
    printf("%s\n", s);
    return 0;
}
