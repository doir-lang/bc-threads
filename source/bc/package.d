/// Imports every `bc` module.
/// Several modules define the same names, such as `create`, so call factories qualified (`bc.threadpool.create`) and use UFCS for operations on handles.
module bc;

public import bc.channel;
public import bc.condition;
public import bc.gate;
public import bc.interner;
public import bc.monitor;
public import bc.mutex;
public import bc.platform;
public import bc.semaphore;
public import bc.spinlock;
public import bc.spinlock.readerlock;
public import bc.spinlock.striped;
public import bc.thread;
public import bc.threadpool;
