/// Single listener with a borrowed context that must outlive the subscription.
pub fn Signal(comptime T: type) type {
    return struct {
        const Self = @This();
        const Listener = struct {
            context: *anyopaque,
            notify: *const fn (*anyopaque, T) void,
        };

        value: T,
        listener: ?Listener = null,
        generation: u64 = 0,

        pub const Subscription = struct {
            signal: *Self,
            generation: u64,

            pub fn detach(self: Subscription) void {
                if (self.signal.generation == self.generation) self.signal.listener = null;
            }
        };

        pub fn subscribe(self: *Self, listener: Listener) error{AlreadyBound}!Subscription {
            if (self.listener != null) return error.AlreadyBound;
            self.generation += 1;
            const token: Subscription = .{ .signal = self, .generation = self.generation };
            self.listener = listener;
            listener.notify(listener.context, self.value);
            return token;
        }

        pub fn set(self: *Self, value: T) void {
            if (@import("std").meta.eql(self.value, value)) return;
            self.value = value;
            if (self.listener) |listener| listener.notify(listener.context, value);
        }
    };
}
