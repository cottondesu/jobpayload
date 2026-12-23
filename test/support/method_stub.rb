# frozen_string_literal: true

# For serial tests only. The replacement receives the receiver and original
# method before the call arguments, so it can intercept just one operation.
module JobPayloadTest::MethodStub
  def with_stubbed(owner, name, replacement)
    original = owner.instance_method(name)
    local = owner.instance_methods(false).include?(name)
    owner.define_method(name) { |*args, **kwargs, &block| replacement.call(self, original, *args, **kwargs, &block) }
    begin
      yield
    ensure
      local ? owner.define_method(name, original) : owner.send(:remove_method, name)
    end
  end
end
