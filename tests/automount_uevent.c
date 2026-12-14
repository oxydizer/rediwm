#include "../src/storage/automount_uevent.h"
#include <assert.h>
int main(void) {
    automount_event e;
    const char add[] = "add@/devices/test\0ACTION=add\0SUBSYSTEM=block\0DEVTYPE=disk\0SEQNUM=123\0DISKSEQ=42";
    assert(automount_parse(add,sizeof add,&e)==1 && e.added && e.sequence==123 && e.disk_sequence==42);
    assert(automount_parse(add,sizeof add-1,&e)==-1);
    const char missing[] = "ACTION=add\0SUBSYSTEM=block\0DEVTYPE=disk\0SEQNUM=123";
    assert(automount_parse(missing,sizeof missing,&e)==-1);
    const char part[] = "ACTION=add\0SUBSYSTEM=block\0DEVTYPE=partition";
    assert(automount_parse(part,sizeof part,&e)==0);
    uint64_t n;
    assert(!automount_number("18446744073709551616",&n));
    return 0;
}
