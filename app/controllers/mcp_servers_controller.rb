# frozen_string_literal: true

class McpServersController < ApplicationController
  before_action :require_authentication
  before_action :load_catalog
  before_action :set_server, only: %i[show edit update destroy service_state]

  def index
    @contexts = current_user.mcp_servers.contexts.order(:name)
    @servers = current_user.mcp_servers.proxyable.includes(:mcp_server_type).order(:name)
    @servers = @servers.where(mcp_server_type_id: params[:mcp_server_type_id]) if params[:mcp_server_type_id].present?
    @servers = @servers.where(service_state: params[:service_state]) if McpServer.aasm.states.map { |state| state.name.to_s }.include?(params[:service_state])
    @servers = @servers.where(id: selected_context.proxied_servers.select(:id)) if selected_context
    @servers = @servers.search(params[:q])
    @user_tags = McpServer.tag_names_for(current_user)
    @active_search_tags = McpServer.parse_search_query(params[:q])[:tags]
  end

  def show
  end

  def new
    @server = current_user.mcp_servers.new
  end

  def create
    @server = current_user.mcp_servers.new(server_params)
    if @server.save
      destination = @server.context? ? mcp_server_path(@server) : auth_mcp_server_path(@server)
      notice = @server.context? ? "Context created — add the servers it should proxy." : "Server created"
      redirect_to destination, notice: notice
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if @server.update(server_params)
      redirect_to @server, notice: "Server updated"
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @server.destroy!
    redirect_to(@server.context? ? contexts_path : mcp_servers_path,
                notice: @server.context? ? "Context deleted" : "Server deleted")
  end

  def service_state
    report = @server.persist_service_probe!
    report = {} unless report.is_a?(Hash)
    response.set_header("X-Emcp-Service-Check", JSON.generate(service_check_diagnostic(report), ascii_only: true))
    render turbo_stream: [
      turbo_stream.replace(
        helpers.dom_id(@server, :service_state),
        partial: "mcp_servers/service_state_badge",
        locals: { server: @server },
      ),
      turbo_stream.replace(
        helpers.dom_id(@server, :service_info),
        partial: "mcp_servers/service_info",
        locals: { server: @server },
      ),
      turbo_stream.replace(
        helpers.dom_id(@server, :catalog_card),
        partial: "shared/catalog_card",
        locals: { server: @server },
      ),
    ]
  end

  def tags
    names = current_user.mcp_servers.flat_map { |server| server.tag_list }.uniq.sort
    query = params[:q].to_s.downcase
    names.select! { |name| name.downcase.include?(query) } if query.present?
    render json: names
  end

  private

  def selected_context
    return if params[:context_id].blank?

    @contexts.find_by(id: params[:context_id])
  end

  def load_catalog
    McpServerType.discover!
    @server_types = McpServerType.where.not(code: "context").sort_by { |type| [ catalog_type_ord(type), type.name.to_s.downcase ] }
  end

  def catalog_type_ord(type)
    type.integration_class.ord
  rescue NameError
    0
  end

  def set_server
    @server = current_user.mcp_servers.find(params[:id])
  end

  def service_check_diagnostic(report)
    auth = report["auth_info"].is_a?(Hash) ? report["auth_info"] : {}
    detail = report["detail"].is_a?(Hash) ? report["detail"] : {}
    {
      "server" => @server.activity_log_code,
      "state" => report["service_state"] || @server.service_state,
      "authenticated" => report["authenticated"] == true,
      "error" => detail["error"].presence || auth["error"].presence,
      "auth" => scrub_service_diagnostic(auth.except("error")),
      "detail" => scrub_service_diagnostic(detail.except("error")),
    }.compact
  end

  def scrub_service_diagnostic(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, item), cleaned|
        next if key.to_s.match?(/token|secret|password|authorization|session|qr|cookie|phone/i)

        cleaned[key] = scrub_service_diagnostic(item)
      end
    when Array
      value.first(20).map { |item| scrub_service_diagnostic(item) }
    else
      value
    end
  end

  def server_params
    permitted = [ :name, :description, :tag_list ]
    permitted << :mcp_server_type_id if action_name == "create"
    permitted << :active if action_name != "create" && @server&.context?
    params.require(:mcp_server).permit(permitted)
  end
end
