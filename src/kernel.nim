## Katana kernel entry: bring up COM1, validate the Limine boot contract,
## install kernel-owned exception tables, validate physical memory, install
## kernel-owned page tables, discover ACPI/MADT, bring up the Local APIC,
## calibrate and start the timer, emit the success line exactly once, run any
## compile-selected self-test, and enter the interrupt-enabled idle loop.

import ./serial
import ./boot/limine
import ./exceptions
import ./fastsyscall
import ./uaccess
import ./memory
import ./paging
import ./console
import ./fs
import ./consoleinput
import ./acpi
import ./apic
import ./timer
import ./irqsafety
import ./fpu
import ./tasks
import ./scheduler
import ./concurrency
import ./schedtest
import ./hwtest
import ./leasetest
import ./irqtest
import ./notifytest
import ./queuetest
import ./consoletest
import ./usermode
import ./tty
import ./usertest
import ./fputest
import ./xsavetest
import ./fastsyscalltest
import ./uaucctest
import ./elftest
import ./fstest
import ./shelltest
import ./fs2test
import ./journaltest
import ./cachetest
import ./nametest
import ./linktest
import ./hardlinktest
import ./permtest
import ./envtest
import ./exectest
import ./forktest
import ./fdtest
import ./pipetest
import ./linetest
import ./jobtest
import ./keyboardtest

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc kmain() {.exportc, cdecl.} =
  if not serial.serialInit():
    # COM1 is unusable, so no diagnostic can be sent; fail closed.
    katanaHalt()

  if not baseRevisionSupported():
    fail("unsupported Limine base revision")

  exceptionsInit()
  let fastSyscallError = fastSyscallInit()
  if fastSyscallError != fscOk:
    fail("CPU lacks SYSCALL/SYSRET support")
  uaccessInit()

  let memoryError = memoryInit()
  if memoryError != meOk:
    bootFailMemory(memoryError)

  let pagingError = pagingInit()
  if pagingError != pgOk:
    bootFailPaging(pagingError)

  let fsError = fsInit()
  if fsError != fsOk:
    bootFailFs(fsError)

  let acpiError = acpiInit()
  if acpiError != acOk:
    bootFailAcpi(acpiError)

  let info = madtInfo()
  let apicError = apicInit(info.lapicPhys, info.bspApicId)
  if apicError != apOk:
    bootFailApic(apicError)

  let intrTest = intrTestVariant()
  if intrTest >= 0:
    if not serial.writeString("KATANA: BOOT OK\n"):
      katanaHalt()
    runInterruptTest(intrTest)
    katanaHalt()

  let timerError = timerInit()
  if timerError != teOk:
    bootFailTimer(timerError)

  let fpuError = fpuInit()
  if fpuError != fpuOk:
    case fpuError
    of fpuNoFxsr: fail("CPU lacks FXSR support")
    of fpuNoSse: fail("CPU lacks SSE support")
    of fpuNoSse2: fail("CPU lacks SSE2 support")
    of fpuBadXsave: fail("CPU XSAVE/AVX state setup failed")
    of fpuOk: discard
  tasksInit()
  userModeInit()

  if not serial.writeString("KATANA: BOOT OK\n"):
    katanaHalt()

  let timeTest = timeTestVariant()
  if timeTest >= 0:
    runTimeTest(timeTest)
    katanaHalt()

  let irqSafetyTest = irqSafetyTestVariant()
  if irqSafetyTest >= 0:
    runIrqSafetyTest(irqSafetyTest)
    katanaHalt()

  let taskTest = taskTestVariant()
  if taskTest >= 0:
    runTaskTest(taskTest)
    katanaHalt()

  let schedTest = schedTestVariant()
  if schedTest >= 0:
    runSchedTest(schedTest)
    katanaHalt()

  let hwTest = hwTestVariant()
  if hwTest >= 0:
    runHwTest(hwTest)
    katanaHalt()

  let leaseTest = leaseTestVariant()
  if leaseTest >= 0:
    runLeaseTest(leaseTest)
    katanaHalt()

  let irqTest = irqTestVariant()
  if irqTest >= 0:
    runIrqTest(irqTest)
    katanaHalt()

  let notifyTest = notifyTestVariant()
  if notifyTest >= 0:
    runNotifyTest(notifyTest)
    katanaHalt()

  let queueTest = queueTestVariant()
  if queueTest >= 0:
    runQueueTest(queueTest)
    katanaHalt()

  let consoleTest = consoleTestVariant()
  if consoleTest >= 0:
    runConsoleTest(consoleTest)
    katanaHalt()

  let userTest = userTestVariant()
  if userTest >= 0:
    runUserTest(userTest)
    katanaHalt()

  let fpuTest = fpuTestVariant()
  if fpuTest >= 0:
    runFpuTest(fpuTest)
    katanaHalt()

  let xsaveTest = xsaveTestVariant()
  if xsaveTest >= 0:
    runXsaveTest()
    katanaHalt()

  let fastSyscallTest = fastSyscallTestVariant()
  if fastSyscallTest >= 0:
    runFastSyscallTest(fastSyscallTest)
    katanaHalt()

  let uaccessTest = uaccessTestVariant()
  if uaccessTest >= 0:
    runUaccessTest(uaccessTest)
    katanaHalt()

  let elfTest = elfTestVariant()
  if elfTest >= 0:
    runElfTest(elfTest)
    katanaHalt()

  let fsTest = fsTestVariant()
  if fsTest >= 0:
    runFsTest(fsTest)
    katanaHalt()

  let shellTest = shellTestVariant()
  if shellTest >= 0:
    runShellTest(shellTest)
    katanaHalt()

  let fs2Test = fs2TestVariant()
  if fs2Test >= 0:
    runFs2Test(fs2Test)
    katanaHalt()

  let journalTest = journalTestVariant()
  if journalTest >= 0:
    runJournalTest()
    katanaHalt()

  let cacheTest = cacheTestVariant()
  if cacheTest >= 0:
    runCacheTest()
    katanaHalt()

  let nameTest = nameTestVariant()
  if nameTest >= 0:
    runNameTest(nameTest)
    katanaHalt()

  let linkTest = linkTestVariant()
  if linkTest >= 0:
    runLinkTest(linkTest)
    katanaHalt()

  let hardlinkTest = hardlinkTestVariant()
  if hardlinkTest >= 0:
    runHardlinkTest(hardlinkTest)
    katanaHalt()

  let permTest = permTestVariant()
  if permTest >= 0:
    runPermTest(permTest)
    katanaHalt()

  let envTest = envTestVariant()
  if envTest >= 0:
    runEnvTest()
    katanaHalt()

  let execTest = execTestVariant()
  if execTest >= 0:
    runExecTest(execTest)
    katanaHalt()

  let forkTest = forkTestVariant()
  if forkTest >= 0:
    runForkTest(forkTest)
    katanaHalt()

  let fdTest = fdTestVariant()
  if fdTest >= 0:
    runFdTest(fdTest)
    katanaHalt()

  let pipeTest = pipeTestVariant()
  if pipeTest >= 0:
    runPipeTest(pipeTest)
    katanaHalt()

  let lineTest = lineTestVariant()
  if lineTest >= 0:
    runLineTest(lineTest)
    katanaHalt()

  let jobTest = jobTestVariant()
  if jobTest >= 0:
    runJobTest(jobTest)
    katanaHalt()

  let keyboardTest = keyboardTestVariant()
  if keyboardTest >= 0:
    runKeyboardTest(keyboardTest)
    katanaHalt()

  if memTestRequested():
    runMemorySelfTest()

  let testVector = excTestVector()
  if testVector >= 0:
    runExceptionTest(testVector)

  let pagingTest = pagingTestVariant()
  if pagingTest >= 0:
    runPagingTest(pagingTest)

  discard consoleInit()
  let consoleErr = consoleInputInit()
  if consoleErr != ciOk:
    bootFailConsole(consoleErr)
  ttyInit()
  let fsMountErr = fsMountWritable()
  if fsMountErr != fsOk:
    bootFailFs(fsMountErr)
  discard schedSelectPolicy(spRoundRobin)
  var initErr = 0'u64
  if spawnInitProcess("/bin/init", initErr) == 0'u32:
    fail("could not spawn /bin/init")
  while true:
    discard taskReapOrphans()
    taskYield()
    while schedAnyReadyExcept(0'u32):
      taskYield()
    timerIdleWaitOnce()
