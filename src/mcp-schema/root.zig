//! mcp-schema — protocol data types and JSON-RPC envelopes.
//!
//! This module is the single source of truth for the wire format. Higher-
//! level modules (`mcp`, `mcp-server`, `mcp-client`) depend on these types
//! but never define their own envelope shapes.

const std = @import("std");

pub const serde_util = @import("serde_util.zig");
pub const RawValue = serde_util.RawValue;

pub const rpc = @import("rpc.zig");
pub const RequestId = rpc.RequestId;
pub const Request = rpc.Request;
pub const Response = rpc.Response;
pub const ResponseError = rpc.ResponseError;
pub const Notification = rpc.Notification;
pub const JsonRpcMessage = rpc.JsonRpcMessage;
pub const JSONRPC_VERSION = rpc.JSONRPC_VERSION;

pub const @"error" = @import("error.zig");
pub const Error = @"error".Error;
pub const ErrorCode = @"error".Code;

pub const version = @import("version.zig");
pub const ProtocolVersion = version.ProtocolVersion;

pub const capabilities = @import("capabilities.zig");
pub const ClientCapabilities = capabilities.ClientCapabilities;
pub const ServerCapabilities = capabilities.ServerCapabilities;

pub const initialize = @import("initialize.zig");
pub const Implementation = initialize.Implementation;
pub const InitializeRequestParams = initialize.InitializeRequestParams;
pub const InitializeResult = initialize.InitializeResult;

pub const content = @import("content.zig");
pub const ContentBlock = content.ContentBlock;
pub const TextContent = content.TextContent;
pub const ImageContent = content.ImageContent;
pub const AudioContent = content.AudioContent;
pub const EmbeddedResource = content.EmbeddedResource;

pub const tool = @import("tool.zig");
pub const Tool = tool.Tool;
pub const CallToolRequestParams = tool.CallToolRequestParams;
pub const CallToolResult = tool.CallToolResult;
pub const ListToolsResult = tool.ListToolsResult;
pub const PaginatedRequestParams = tool.PaginatedRequestParams;

pub const resource = @import("resource.zig");
pub const Resource = resource.Resource;
pub const ResourceTemplate = resource.ResourceTemplate;
pub const ResourceContents = resource.ResourceContents;
pub const ListResourcesResult = resource.ListResourcesResult;
pub const ListResourceTemplatesResult = resource.ListResourceTemplatesResult;
pub const ReadResourceRequestParams = resource.ReadResourceRequestParams;
pub const ReadResourceResult = resource.ReadResourceResult;
pub const SubscribeRequestParams = resource.SubscribeRequestParams;
pub const UnsubscribeRequestParams = resource.UnsubscribeRequestParams;
pub const ResourceUpdatedNotificationParams = resource.ResourceUpdatedNotificationParams;

pub const completion = @import("completion.zig");
pub const Reference = completion.Reference;
pub const PromptReference = completion.PromptReference;
pub const ResourceReference = completion.ResourceReference;
pub const ArgumentInfo = completion.ArgumentInfo;
pub const CompleteRequestParams = completion.CompleteRequestParams;
pub const CompletionInfo = completion.CompletionInfo;
pub const CompleteResult = completion.CompleteResult;

pub const metadata = @import("metadata.zig");
pub const Annotations = metadata.Annotations;
pub const Icon = metadata.Icon;
pub const IconTheme = metadata.IconTheme;
pub const ToolAnnotations = metadata.ToolAnnotations;
pub const ToolExecution = metadata.ToolExecution;
pub const TaskSupport = metadata.TaskSupport;
pub const Meta = metadata.Meta;

pub const sampling = @import("sampling.zig");
pub const SamplingMessage = sampling.SamplingMessage;
pub const ContextInclusion = sampling.ContextInclusion;
pub const ModelHint = sampling.ModelHint;
pub const ModelPreferences = sampling.ModelPreferences;
pub const CreateMessageRequestParams = sampling.CreateMessageRequestParams;
pub const CreateMessageResult = sampling.CreateMessageResult;

pub const roots = @import("roots.zig");
pub const Root = roots.Root;
pub const ListRootsResult = roots.ListRootsResult;

pub const elicitation = @import("elicitation.zig");
pub const ElicitationAction = elicitation.ElicitationAction;
pub const CreateElicitationRequestParams = elicitation.CreateElicitationRequestParams;
pub const CreateElicitationResult = elicitation.CreateElicitationResult;

pub const notifications = @import("notifications.zig");
pub const CancelledNotificationParams = notifications.CancelledNotificationParams;
pub const ProgressNotificationParams = notifications.ProgressNotificationParams;
pub const LoggingLevel = notifications.LoggingLevel;
pub const LoggingMessageNotificationParams = notifications.LoggingMessageNotificationParams;

pub const prompt = @import("prompt.zig");
pub const Prompt = prompt.Prompt;
pub const PromptArgument = prompt.PromptArgument;
pub const PromptMessage = prompt.PromptMessage;
pub const Role = prompt.Role;
pub const ListPromptsResult = prompt.ListPromptsResult;
pub const GetPromptRequestParams = prompt.GetPromptRequestParams;
pub const GetPromptResult = prompt.GetPromptResult;

test {
    std.testing.refAllDecls(@This());
}
